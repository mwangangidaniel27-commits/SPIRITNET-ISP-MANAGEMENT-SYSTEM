// Daraja STK Push result callback.  URL: /pay-callback?p=<payment id>&s=<hmac(payment id)>
// FAIL CLOSED: a payment completes only when (1) the URL signature is valid, (2) the callback matches
// the payment's CheckoutRequestID, receipt format and expected amount, and (3) Safaricom's STK Query
// API confirms success with the tenant's own credentials. Anything else leaves it pending; the
// portal status poll re-verifies later, and a timeout job fails it after 10 minutes.
import { adminClient, callerAllowed, json, loadPaymentConfig, verify } from "../_shared/util.ts";
import { stkQuery } from "../_shared/daraja.ts";
import { decideStkCallback, parseStkCallback } from "../_shared/verify.ts";

const db = adminClient();
const ACK = { ResultCode: 0, ResultDesc: "Accepted" };

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  if (!callerAllowed(req, "DARAJA_CALLBACK_CIDRS")) return json({ error: "forbidden" }, 403);
  const url = new URL(req.url);
  const paymentId = url.searchParams.get("p") ?? "";
  if (!(await verify(paymentId, url.searchParams.get("s")))) return json({ error: "bad signature" }, 401);

  const body = await req.json().catch(() => null);
  const cb = parseStkCallback(body);

  const { data: pay } = await db.from("payments")
    .select("id,tenant_id,provider,status,checkout_id,expected_amount,amount").eq("id", paymentId).maybeSingle();
  if (!pay || pay.provider !== "mpesa_stk") return json(ACK);

  let cfg;
  try {
    cfg = await loadPaymentConfig(db, pay.tenant_id);
  } catch {
    console.error("pay-callback: tenant has no payment config", pay.tenant_id);
    return json(ACK);
  }
  // only spend an STK Query when the callback is otherwise plausible
  const query = cb && cb.checkoutId === pay.checkout_id ? await stkQuery(cfg, cb.checkoutId) : null;
  const d = decideStkCallback(
    { ...pay, expected_amount: pay.expected_amount === null ? null : Number(pay.expected_amount), amount: Number(pay.amount) },
    cb, query,
  );

  switch (d.action) {
    case "complete": {
      const { error } = await db.rpc("complete_payment", {
        p_payment: pay.id, p_reference: d.reference, p_amount: d.amount, p_phone: d.phone, p_payer: null, p_raw: body,
      });
      if (error) console.error("complete_payment", error.message);
      break;
    }
    case "fail":
      await db.rpc("fail_payment", { p_payment: pay.id, p_reason: d.reason, p_raw: body });
      break;
    case "defer":
      console.warn("pay-callback deferred", pay.id, d.reason);
      await db.from("payments").update({ failure_reason: `unverified: ${d.reason}`.slice(0, 300) }).eq("id", pay.id).eq("status", "pending");
      break;
    case "ignore":
      console.warn("pay-callback ignored", pay.id, d.reason);
  }
  return json(ACK);
});
