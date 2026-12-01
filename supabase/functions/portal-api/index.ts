// Public API used by the MikroTik captive portal and the customer "pay" page.
// No JWT: callers are anonymous hotspot users. Everything is scoped by tenant slug and
// only non-sensitive data is returned.
//
//   GET  ?action=plans&tenant=<slug>
//   POST {action:"buy", tenant, plan_id, phone, mac?, method?:"mpesa"|"card_bank"}
//   GET  ?action=status&id=<payment id>
//   POST {action:"voucher", tenant, code, mac?}
//   POST {action:"pay_account", tenant, account_no, phone, amount?}
import { adminClient, corsHeaders, json, normalizePhone } from "../_shared/util.ts";
import { PayMethod, startPayment } from "../_shared/payments.ts";

const db = adminClient();

async function tenantBySlug(slug: string | null) {
  if (!slug) return null;
  const { data } = await db.from("portal_tenants").select("*").eq("slug", slug.toLowerCase()).maybeSingle();
  return data;
}

async function tooManyPending(tenantId: string, phone: string) {
  const since = new Date(Date.now() - 2 * 60 * 1000).toISOString();
  const { count } = await db.from("payments").select("id", { count: "exact", head: true })
    .eq("tenant_id", tenantId).eq("phone", phone).eq("status", "pending").gte("created_at", since);
  return (count ?? 0) >= 3;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  const url = new URL(req.url);
  const body = req.method === "POST" ? await req.json().catch(() => ({})) : {};
  const action = (body.action ?? url.searchParams.get("action")) as string;

  try {
    switch (action) {
      case "plans": {
        const t = await tenantBySlug(url.searchParams.get("tenant"));
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const { data: plans } = await db.from("plans")
          .select("id,name,price,duration_minutes,download_kbps,upload_kbps,data_cap_mb,devices")
          .eq("tenant_id", t.id).eq("service", "hotspot").eq("is_active", true).eq("is_public", true)
          .order("sort_order");
        const { data: cfg } = await db.from("tenant_payment_configs")
          .select("intasend_publishable_key").eq("tenant_id", t.id).maybeSingle();
        return json({
          isp: { name: t.name, support_phone: t.support_phone, brand_color: t.brand_color },
          plans,
          methods: ["mpesa", ...(cfg?.intasend_publishable_key ? ["card_bank"] : [])],
        });
      }

      case "buy": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const phone = normalizePhone(body.phone);
        if (!phone) return json({ error: "Enter a valid Safaricom/Airtel number e.g. 0712345678" }, 400);
        if (await tooManyPending(t.id, phone)) return json({ error: "Please complete the previous request first" }, 429);
        const { data: plan } = await db.from("plans").select("id,name,price")
          .eq("id", body.plan_id).eq("tenant_id", t.id).eq("is_active", true).eq("service", "hotspot").maybeSingle();
        if (!plan) return json({ error: "Package not found" }, 404);
        const out = await startPayment(db, {
          tenantId: t.id,
          amount: Number(plan.price),
          phone,
          method: (body.method as PayMethod) ?? "mpesa",
          intent: { kind: "hotspot", plan_id: plan.id, mac: body.mac ?? null },
          accountRef: "WIFI",
          description: plan.name,
          redirectUrl: body.redirect_url,
        });
        return json(out);
      }

      case "status": {
        const id = url.searchParams.get("id") ?? body.id;
        const { data: p } = await db.from("payments")
          .select("status,failure_reason,intent,service_account_id,service_accounts(username,password,expires_at)")
          .eq("id", id).maybeSingle();
        if (!p) return json({ error: "Not found" }, 404);
        // deno-lint-ignore no-explicit-any
        const acc = (p as any).service_accounts;
        return json({
          status: p.status,
          reason: p.failure_reason,
          ...(p.status === "completed" && acc
            ? { username: acc.username, password: acc.password, expires_at: acc.expires_at }
            : {}),
        });
      }

      case "voucher": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const { data, error } = await db.rpc("redeem_voucher", { p_tenant: t.id, p_code: String(body.code ?? ""), p_mac: body.mac ?? null });
        if (error) throw error;
        return json(data, data?.ok ? 200 : 400);
      }

      case "pay_account": {
        const t = await tenantBySlug(body.tenant);
        if (!t) return json({ error: "Unknown ISP" }, 404);
        const phone = normalizePhone(body.phone);
        if (!phone) return json({ error: "Invalid phone number" }, 400);
        const { data: c } = await db.from("customers").select("id,account_no,balance")
          .eq("tenant_id", t.id).ilike("account_no", String(body.account_no ?? "").trim()).maybeSingle();
        if (!c) return json({ error: "Account not found" }, 404);
        let amount = Number(body.amount);
        if (!amount) {
          // default: price of the cheapest due plan minus wallet balance
          const { data: accs } = await db.from("service_accounts").select("plans(price)").eq("customer_id", c.id);
          // deno-lint-ignore no-explicit-any
          const due = (accs ?? []).reduce((s: number, a: any) => s + Number(a.plans?.price ?? 0), 0);
          amount = Math.max(due - Number(c.balance), 1);
        }
        const out = await startPayment(db, {
          tenantId: t.id, amount, phone, method: (body.method as PayMethod) ?? "mpesa",
          intent: { kind: "account", customer_id: c.id }, accountRef: c.account_no, description: "Internet",
        });
        return json({ ...out, amount });
      }

      default:
        return json({ error: "Unknown action" }, 400);
    }
  } catch (e) {
    console.error(action, e);
    return json({ error: (e as Error).message ?? "Server error" }, 500);
  }
});
