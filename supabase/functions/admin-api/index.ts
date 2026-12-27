// Authenticated admin actions that need server-side secrets (called from the Flutter admin app).
//   {action:"register_c2b", tenant_id}
//   {action:"request_payment", customer_id, phone?, amount}
//   {action:"install_command", router_id, regenerate?}
//   {action:"c2b_urls", tenant_id}
import { reusableToken } from "../_shared/install_token.ts";
import { adminClient, corsHeaders, functionsBase, json, loadPaymentConfig, normalizePhone, randomHex, sign, userClient } from "../_shared/util.ts";
import { registerC2B } from "../_shared/daraja.ts";
import { startPayment } from "../_shared/payments.ts";

const db = adminClient();

async function c2bUrls(tenantId: string) {
  const s = await sign(tenantId);
  const base = `${functionsBase()}/pay-confirm?t=${tenantId}&s=${s}`;
  return { confirmation: `${base}&type=confirmation`, validation: `${base}&type=validation` };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  const uc = userClient(req);
  const { data: { user } } = await uc.auth.getUser();
  if (!user) return json({ error: "Unauthorized" }, 401);

  const body = await req.json().catch(() => ({}));
  const can = async (tenantId: string, roles: string[]) => {
    const { data } = await uc.rpc("is_member", { t: tenantId, roles });
    return data === true;
  };

  try {
    switch (body.action) {
      case "c2b_urls": {
        if (!(await can(body.tenant_id, ["owner", "admin"]))) return json({ error: "Forbidden" }, 403);
        return json(await c2bUrls(body.tenant_id));
      }
      case "register_c2b": {
        if (!(await can(body.tenant_id, ["owner", "admin"]))) return json({ error: "Forbidden" }, 403);
        const cfg = await loadPaymentConfig(db, body.tenant_id);
        const urls = await c2bUrls(body.tenant_id);
        const r = await registerC2B(cfg, urls.confirmation, urls.validation);
        return json(r, r.ok ? 200 : 400);
      }
      case "request_payment": {
        const amount = Number(body.amount);
        if (!Number.isFinite(amount) || amount < 1 || amount > 150000) return json({ error: "Invalid amount" }, 400);
        const { data: c } = await db.from("customers").select("id,tenant_id,phone,account_no").eq("id", body.customer_id).maybeSingle();
        if (!c || !(await can(c.tenant_id, ["owner", "admin", "finance", "support"]))) return json({ error: "Forbidden" }, 403);
        const phone = normalizePhone(body.phone ?? c.phone);
        if (!phone) return json({ error: "Customer has no valid phone" }, 400);
        const out = await startPayment(db, {
          tenantId: c.tenant_id, amount, phone, method: "mpesa",
          intent: { kind: "account", customer_id: c.id }, accountRef: c.account_no,
          description: "Internet", createdBy: user.id,
        });
        return json({ payment_id: out.payment_id });
      }
      case "install_command": {
        const { data: r } = await db.from("routers").select("id,tenant_id,install_token,install_token_expires_at")
          .eq("id", body.router_id).maybeSingle();
        if (!r || !(await can(r.tenant_id, ["owner", "admin"]))) return json({ error: "Forbidden" }, 403);
        // the same link is shown until it is about to expire; "regenerate" cancels it (e.g. if it leaked)
        let token = body.regenerate === true ? null : reusableToken(r.install_token, r.install_token_expires_at);
        let expires = r.install_token_expires_at;
        if (!token) {
          token = randomHex(18);
          expires = new Date(Date.now() + 24 * 3600 * 1000).toISOString();
          const { error: upErr } = await db.from("routers").update({ install_token: token, install_token_expires_at: expires }).eq("id", r.id);
          if (upErr) throw upErr;
        }
        const url = `${functionsBase()}/router-script?token=${token}`;
        return json({
          url,
          command: `/tool fetch url="${url}" dst-path=spiritnet.rsc; :delay 3s; /import file-name=spiritnet.rsc`,
          expires_at: expires,
        });
      }
      default:
        return json({ error: "Unknown action" }, 400);
    }
  } catch (e) {
    console.error(body.action, e);
    return json({ error: (e as Error).message }, 500);
  }
});
