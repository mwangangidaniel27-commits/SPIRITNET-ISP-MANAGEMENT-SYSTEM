// IntaSend collection webhook (M-Pesa via IntaSend, cards, bank/PesaLink).
// Configure in the IntaSend dashboard: URL = /intasend-webhook?t=<tenant id>, plus a challenge string
// equal to tenant_payment_configs.intasend_webhook_challenge.
// FAIL CLOSED: the webhook body is only a hint. The invoice is re-fetched from IntaSend with the
// tenant's secret key; if that fails we return 503 so IntaSend retries, and nothing is credited.
import { adminClient, json, loadPaymentConfig } from "../_shared/util.ts";
import { intasendStatus } from "../_shared/intasend.ts";
import { decideIntasend, INTASEND_ID, timingSafeEqual } from "../_shared/verify.ts";

const db = adminClient();
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const tenantId = new URL(req.url).searchParams.get("t") ?? "";
  if (!UUID.test(tenantId)) return json({ error: "unknown tenant" }, 404);
  const b = await req.json().catch(() => ({}));

  let cfg;
  try {
    cfg = await loadPaymentConfig(db, tenantId);
  } catch {
    return json({ error: "unknown tenant" }, 404);
  }
  const challenge = typeof b.challenge === "string" ? b.challenge : "";
  if (!cfg.intasend_webhook_challenge || !timingSafeEqual(challenge, cfg.intasend_webhook_challenge)) {
    return json({ error: "bad challenge" }, 401);
  }

  const invoiceId = typeof b.invoice_id === "string" ? b.invoice_id : "";
  if (!INTASEND_ID.test(invoiceId)) return json({ ok: true });

  const inv = await intasendStatus(cfg, invoiceId);
  const apiRef = inv?.api_ref;
  const { data: pay } = apiRef && UUID.test(apiRef)
    ? await db.from("payments").select("id,status,checkout_id,expected_amount,amount")
      .eq("id", apiRef).eq("tenant_id", tenantId).eq("provider", "intasend").maybeSingle()
    : { data: null };

  const d = decideIntasend(
    pay ? { ...pay, expected_amount: pay.expected_amount === null ? null : Number(pay.expected_amount), amount: Number(pay.amount) } : null,
    invoiceId, inv,
  );

  switch (d.action) {
    case "complete": {
      const { error } = await db.rpc("complete_payment", {
        p_payment: pay!.id, p_reference: d.reference, p_amount: d.amount, p_phone: d.phone, p_payer: null, p_raw: { webhook: b, verified: inv },
      });
      if (error) return json({ error: "retry" }, 500);
      break;
    }
    case "external": {
      // payment link / not initiated by us; api_ref may carry an account number
      const { error } = await db.rpc("ingest_external_payment", {
        p_tenant: tenantId, p_provider: "intasend", p_reference: d.reference, p_amount: d.amount,
        p_phone: d.phone, p_account_ref: d.accountRef, p_payer: null, p_raw: { webhook: b, verified: inv },
      });
      if (error) return json({ error: "retry" }, 500);
      break;
    }
    case "fail":
      if (pay) await db.rpc("fail_payment", { p_payment: pay.id, p_reason: d.reason, p_raw: b });
      break;
    case "defer":
      if (!inv) return json({ error: "verification unavailable, retry" }, 503);
      break;
    case "ignore":
      console.warn("intasend ignored", invoiceId, d.reason);
  }
  return json({ ok: true });
});
