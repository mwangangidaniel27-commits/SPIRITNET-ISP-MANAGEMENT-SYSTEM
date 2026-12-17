// Public API used by the MikroTik captive portal and the customer "pay" page.
// No JWT: callers are anonymous. Protections:
//  - DB-backed rate limits per phone, per caller IP, per tenant and per MAC (shared across instances)
//  - hotspot credentials are only returned to the holder of the one-time claim token from "buy"
//  - account payments require the phone registered on the account
//
//   GET  ?action=plans&tenant=<slug>
//   POST {action:"buy", tenant, plan_id, phone, mac?, method?:"mpesa"|"card_bank"}  -> {payment_id, claim_token}
//   POST {action:"status", id, token}
//   POST {action:"voucher", tenant, code, mac?}
//   POST {action:"pay_account", tenant, account_no, phone, amount?}
//   POST {action:"request_install", tenant, plan_id, name, phone, location}   (PPPoE / home internet lead)
import { adminClient, allow, clientIp, corsHeaders, json, normalizePhone, sha256Hex } from "../_shared/util.ts";
import { PayMethod, reconcilePayment, startPayment } from "../_shared/payments.ts";
import { timingSafeEqual } from "../_shared/verify.ts";

const db = adminClient();
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAC = /^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$/;
const SLUG = /^[a-z0-9-]{3,32}$/;

async function tenantBySlug(slug: unknown) {
  if (typeof slug !== "string" || !SLUG.test(slug.toLowerCase())) return null;
  const { data } = await db.from("portal_tenants").select("*").eq("slug", slug.toLowerCase()).maybeSingle();
  return data;
}

const tooMany = () => json({ error: "Too many requests. Please wait a minute and try again." }, 429);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  const url = new URL(req.url);
  const body = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const action = String(body.action ?? url.searchParams.get("action") ?? "");
  const ip = clientIp(req);
  const mac = typeof body.mac === "string" && MAC.test(body.mac) ? body.mac.toUpperCase() : null;

  // coarse per-IP ceiling (a whole hotspot shares one public IP, so this is generous)
  if (!(await allow(db, `ip:${ip}`, 240, 60))) return tooMany();

  try {
    switch (action) {
      case "plans": {
        const t = await tenantBySlug(url.searchParams.get("tenant"));
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const cols = "id,name,price,duration_minutes,download_kbps,upload_kbps,data_cap_mb,devices";
        const { data: plans } = await db.from("plans").select(cols)
          .eq("tenant_id", t.id).eq("service", "hotspot").eq("is_active", true).eq("is_public", true)
          .is("archived_at", null).order("sort_order");
        // PPPoE packages are not sold instantly (they need an installation + login): shown for
        // installation requests and bill payment only
        const { data: homePlans } = await db.from("plans").select(cols)
          .eq("tenant_id", t.id).eq("service", "pppoe").eq("is_active", true).eq("is_public", true)
          .is("archived_at", null).order("sort_order");
        const { data: cfg } = await db.from("tenant_payment_configs")
          .select("intasend_publishable_key").eq("tenant_id", t.id).maybeSingle();
        return json({
          isp: { name: t.name, support_phone: t.support_phone, brand_color: t.brand_color },
          plans,
          home_plans: homePlans ?? [],
          methods: ["mpesa", ...(cfg?.intasend_publishable_key ? ["card_bank"] : [])],
        });
      }

      case "buy": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const phone = normalizePhone(body.phone);
        if (!phone) return json({ error: "Enter a valid Safaricom/Airtel number e.g. 0712345678" }, 400);
        if (typeof body.plan_id !== "string" || !UUID.test(body.plan_id)) return json({ error: "Package not found" }, 404);
        if (!(await allow(db, `buy:phone:${phone}`, 3, 120)) || !(await allow(db, `buy:phone-h:${phone}`, 15, 3600)) ||
            !(await allow(db, `buy:tenant:${t.id}`, 300, 60))) return tooMany();
        const { data: plan } = await db.from("plans").select("id,name,price")
          .eq("id", body.plan_id).eq("tenant_id", t.id).eq("is_active", true).eq("service", "hotspot")
          .is("archived_at", null).maybeSingle();
        if (!plan) return json({ error: "Package not found" }, 404);
        const method: PayMethod = body.method === "card_bank" ? "card_bank" : "mpesa";
        const out = await startPayment(db, {
          tenantId: t.id, amount: Number(plan.price), phone, method,
          intent: { kind: "hotspot", plan_id: plan.id, mac },
          accountRef: "WIFI", description: plan.name,
          redirectUrl: typeof body.redirect_url === "string" && body.redirect_url.startsWith("http://") ? body.redirect_url : undefined,
        });
        return json(out);
      }

      case "status": {
        const id = String(body.id ?? "");
        const token = String(body.token ?? "");
        if (!UUID.test(id) || !/^[a-f0-9]{48}$/.test(token)) return json({ error: "Not found" }, 404);
        if (!(await allow(db, `status:${id}`, 60, 60))) return tooMany();
        const { data: p0 } = await db.from("payments").select("status,claim_hash").eq("id", id).maybeSingle();
        if (!p0 || !p0.claim_hash || !timingSafeEqual(p0.claim_hash, await sha256Hex(token))) return json({ error: "Not found" }, 404);
        if (p0.status === "pending") await reconcilePayment(db, id).catch((e) => console.warn("reconcile", e.message));
        const { data: p } = await db.from("payments")
          .select("status,failure_reason,service_account_id,service_accounts(username,password,expires_at)")
          .eq("id", id).single();
        if (!p) return json({ error: "Not found" }, 404);
        // deno-lint-ignore no-explicit-any
        const acc = (p as any).service_accounts;
        return json({
          status: p.status,
          reason: p.status === "unmatched" ? "Payment received but could not be applied. Contact support." : p.failure_reason,
          ...(p.status === "completed" && acc ? { username: acc.username, password: acc.password, expires_at: acc.expires_at } : {}),
        });
      }

      case "voucher": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const code = String(body.code ?? "").toUpperCase().replace(/[\s-]/g, "");
        if (!/^[A-Z0-9]{6,16}$/.test(code)) return json({ ok: false, error: "Invalid voucher" }, 400);
        // brute-force protection: per device, per IP and per ISP
        if (!(await allow(db, `vou:mac:${t.id}:${mac ?? ip}`, 5, 600)) || !(await allow(db, `vou:ip:${ip}`, 30, 600)) ||
            !(await allow(db, `vou:tenant:${t.id}`, 300, 600))) return tooMany();
        const { data, error } = await db.rpc("redeem_voucher", { p_tenant: t.id, p_code: code, p_mac: mac });
        if (error) throw error;
        return json(data, data?.ok ? 200 : 400);
      }

      case "pay_account": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const phone = normalizePhone(body.phone);
        const accountNo = String(body.account_no ?? "").trim();
        if (!phone || !/^[A-Za-z0-9-]{2,20}$/.test(accountNo)) return json({ error: "Account not found or phone does not match" }, 404);
        if (!(await allow(db, `pay:phone:${phone}`, 3, 120)) || !(await allow(db, `pay:acct:${t.id}:${accountNo.toUpperCase()}`, 5, 600))) return tooMany();
        const { data: c } = await db.from("customers").select("id,account_no,balance,phone")
          .eq("tenant_id", t.id).ilike("account_no", accountNo).maybeSingle();
        // identical answer whether the account is missing or the phone is wrong (no enumeration)
        if (!c || !c.phone || c.phone !== phone) return json({ error: "Account not found or phone does not match" }, 404);
        let amount = Number(body.amount);
        if (!amount) {
          const { data: accs } = await db.from("service_accounts").select("plans(price)").eq("customer_id", c.id).eq("service", "pppoe");
          // deno-lint-ignore no-explicit-any
          const due = (accs ?? []).reduce((s: number, a: any) => s + Number(a.plans?.price ?? 0), 0);
          amount = Math.max(due - Number(c.balance), 1);
        }
        if (!Number.isFinite(amount) || amount < 1 || amount > 150000) return json({ error: "Invalid amount" }, 400);
        const out = await startPayment(db, {
          tenantId: t.id, amount, phone, method: body.method === "card_bank" ? "card_bank" : "mpesa",
          intent: { kind: "account", customer_id: c.id }, accountRef: c.account_no, description: "Internet",
        });
        return json({ payment_id: out.payment_id, checkout_url: (out as { checkout_url?: string }).checkout_url, amount });
      }

      case "request_install": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const phone = normalizePhone(body.phone);
        const name = String(body.name ?? "").replace(/[\r\n<>"$\\`]/g, " ").trim().slice(0, 80);
        const location = String(body.location ?? "").replace(/[\r\n<>"$\\`]/g, " ").trim().slice(0, 160);
        if (!phone) return json({ error: "Enter a valid phone number e.g. 0712345678" }, 400);
        if (name.length < 2 || location.length < 2) return json({ error: "Enter your name and location" }, 400);
        if (typeof body.plan_id !== "string" || !UUID.test(body.plan_id)) return json({ error: "Package not found" }, 404);
        if (!(await allow(db, `install:phone:${phone}`, 2, 3600)) || !(await allow(db, `install:tenant:${t.id}`, 60, 3600))) return tooMany();
        const { data: plan } = await db.from("plans").select("id,name,price")
          .eq("id", body.plan_id).eq("tenant_id", t.id).eq("service", "pppoe").eq("is_active", true)
          .eq("is_public", true).is("archived_at", null).maybeSingle();
        if (!plan) return json({ error: "Package not found" }, 404);
        const { data: ticket, error } = await db.from("tickets").insert({
          tenant_id: t.id, subject: `Installation request: ${plan.name} - ${name}`.slice(0, 200),
          channel: "portal", priority: "high", contact_phone: phone,
        }).select("id").single();
        if (error) throw error;
        await db.from("ticket_messages").insert({
          ticket_id: ticket.id, tenant_id: t.id,
          body: `New home internet request from the WiFi portal.\nName: ${name}\nPhone: ${phone}\nLocation: ${location}\nPackage: ${plan.name} (KES ${plan.price}/month)`,
        });
        await db.rpc("queue_sms", {
          p_tenant: t.id, p_phone: phone,
          p_message: `Hi ${name.split(" ")[0]}, ${t.name} received your request for ${plan.name} home internet. We will call you shortly to arrange installation.`,
          p_key: `install:${ticket.id}`,
        });
        return json({ ok: true });
      }

      default:
        return json({ error: "Unknown action" }, 400);
    }
  } catch (e) {
    console.error(action, e);
    return json({ error: "Payment service unavailable, please try again" }, 500);
  }
});
