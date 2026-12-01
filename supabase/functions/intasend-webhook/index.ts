// IntaSend collection webhook (M-Pesa via IntaSend, cards, bank/PesaLink).
// Configure in the IntaSend dashboard: URL = /intasend-webhook?t=<tenant id>, plus a challenge string
// which must match tenant_payment_configs.intasend_webhook_challenge.
import { adminClient, json, loadPaymentConfig } from "../_shared/util.ts";
import { intasendStatus } from "../_shared/intasend.ts";

const db = adminClient();

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const tenantId = url.searchParams.get("t") ?? "";
  const b = await req.json().catch(() => ({}));

  let cfg;
  try {
    cfg = await loadPaymentConfig(db, tenantId);
  } catch {
    return json({ error: "unknown tenant" }, 404);
  }
  if (!cfg.intasend_webhook_challenge || b.challenge !== cfg.intasend_webhook_challenge) {
    return json({ error: "bad challenge" }, 401);
  }

  const invoiceId: string | undefined = b.invoice_id;
  if (!invoiceId) return json({ ok: true });

  // Re-fetch from IntaSend instead of trusting the body
  const inv = (await intasendStatus(cfg, invoiceId).catch(() => undefined)) ?? b;
  const state = String(inv.state ?? b.state).toUpperCase();
  const apiRef: string = inv.api_ref ?? b.api_ref; // our payment id when we initiated it

  const { data: pay } = apiRef
    ? await db.from("payments").select("id").eq("id", apiRef).eq("tenant_id", tenantId).maybeSingle()
    : { data: null };

  if (state === "COMPLETE") {
    if (pay) {
      await db.rpc("complete_payment", {
        p_payment: pay.id,
        p_reference: invoiceId,
        p_amount: Number(inv.value ?? b.value) || null,
        p_phone: inv.account ?? b.account ?? null,
        p_payer: null,
        p_raw: b,
      });
    } else {
      // Payment link / unknown api_ref: treat like a direct payment, api_ref may be the account number
      await db.rpc("ingest_external_payment", {
        p_tenant: tenantId, p_provider: "intasend", p_reference: invoiceId,
        p_amount: Number(inv.value ?? b.value), p_phone: inv.account ?? null,
        p_account_ref: apiRef ?? "", p_payer: null, p_raw: b,
      });
    }
  } else if (state === "FAILED" && pay) {
    await db.rpc("fail_payment", { p_payment: pay.id, p_reason: b.failed_reason ?? "Failed", p_raw: b });
  }
  return json({ ok: true });
});
