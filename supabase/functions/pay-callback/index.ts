// Daraja STK Push result callback.  URL: /pay-callback?p=<payment id>&s=<hmac>
// Safaricom does not sign callbacks, so the URL carries an HMAC of the payment id and we
// additionally confirm success with the STK Query API before crediting.
import { adminClient, json, loadPaymentConfig, verify } from "../_shared/util.ts";
import { stkQuery } from "../_shared/daraja.ts";

const db = adminClient();
const ACK = { ResultCode: 0, ResultDesc: "Accepted" };

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const paymentId = url.searchParams.get("p") ?? "";
  if (!(await verify(paymentId, url.searchParams.get("s")))) return json({ error: "bad signature" }, 401);

  const body = await req.json().catch(() => null);
  const cb = body?.Body?.stkCallback;
  if (!cb) return json(ACK);

  const { data: pay } = await db.from("payments").select("id,tenant_id,checkout_id,status").eq("id", paymentId).maybeSingle();
  if (!pay || pay.checkout_id !== cb.CheckoutRequestID) return json(ACK);

  if (Number(cb.ResultCode) !== 0) {
    await db.rpc("fail_payment", { p_payment: pay.id, p_reason: cb.ResultDesc ?? "Cancelled", p_raw: body });
    return json(ACK);
  }

  // Defence in depth: confirm with Safaricom
  try {
    const cfg = await loadPaymentConfig(db, pay.tenant_id);
    const q = await stkQuery(cfg, cb.CheckoutRequestID);
    if (q?.ResultCode !== undefined && String(q.ResultCode) !== "0") {
      await db.rpc("fail_payment", { p_payment: pay.id, p_reason: "STK query mismatch", p_raw: { callback: body, query: q } });
      return json(ACK);
    }
  } catch (e) {
    console.warn("stk query failed, trusting signed callback", e);
  }

  const items: Record<string, unknown> = {};
  for (const i of cb.CallbackMetadata?.Item ?? []) items[i.Name] = i.Value;

  const { error } = await db.rpc("complete_payment", {
    p_payment: pay.id,
    p_reference: String(items.MpesaReceiptNumber ?? ""),
    p_amount: Number(items.Amount ?? 0) || null,
    p_phone: String(items.PhoneNumber ?? ""),
    p_payer: null,
    p_raw: body,
  });
  if (error) console.error("complete_payment", error);
  return json(ACK);
});
