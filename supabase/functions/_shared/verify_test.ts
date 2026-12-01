import {
  checkC2B, decideIntasend, decideStkCallback, decideStkQueryOnly, ipv4InCidrs, parseStkCallback, PendingPayment, timingSafeEqual,
} from "./verify.ts";

function eq(a: unknown, b: unknown, m: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${m}: got ${JSON.stringify(a)}, want ${JSON.stringify(b)}`);
}

const pending: PendingPayment = { id: "p1", status: "pending", checkout_id: "ws_CO_011220261200001", expected_amount: 50, amount: 50 };
const okBody = (over: Record<string, unknown> = {}) => ({
  Body: {
    stkCallback: {
      MerchantRequestID: "m", CheckoutRequestID: "ws_CO_011220261200001", ResultCode: 0, ResultDesc: "ok",
      CallbackMetadata: { Item: [
        { Name: "Amount", Value: 50 }, { Name: "MpesaReceiptNumber", Value: "TL1ABC2DEF" }, { Name: "PhoneNumber", Value: 254712345678 },
        ...Object.entries(over).map(([Name, Value]) => ({ Name, Value })),
      ] },
    },
  },
});
const CONFIRMED = { resultCode: "0" };

Deno.test("STK: complete only when callback valid AND query confirms", () => {
  eq(decideStkCallback(pending, parseStkCallback(okBody()), CONFIRMED).action, "complete", "happy path");
});

Deno.test("STK: fail closed when verification unavailable", () => {
  eq(decideStkCallback(pending, parseStkCallback(okBody()), null).action, "defer", "query network error");
  eq(decideStkCallback(pending, parseStkCallback(okBody()), { resultCode: null }).action, "defer", "query no verdict");
  eq(decideStkCallback(pending, parseStkCallback(okBody()), { resultCode: "1032" }).action, "defer", "query disagrees");
});

Deno.test("STK: forged / tampered callbacks are not completed", () => {
  const amountTampered = okBody();
  amountTampered.Body.stkCallback.CallbackMetadata.Item[0].Value = 5;
  eq(decideStkCallback(pending, parseStkCallback(amountTampered), CONFIRMED).action, "defer", "amount mismatch");
  const badReceipt = okBody();
  badReceipt.Body.stkCallback.CallbackMetadata.Item[1].Value = "x'; drop";
  eq(decideStkCallback(pending, parseStkCallback(badReceipt), CONFIRMED).action, "defer", "bad receipt");
  const noAmount = okBody();
  noAmount.Body.stkCallback.CallbackMetadata.Item.splice(0, 1);
  eq(decideStkCallback(pending, parseStkCallback(noAmount), CONFIRMED).action, "defer", "missing amount");
  const otherCheckout = okBody();
  otherCheckout.Body.stkCallback.CheckoutRequestID = "ws_CO_999999999999";
  eq(decideStkCallback(pending, parseStkCallback(otherCheckout), CONFIRMED).action, "ignore", "checkout mismatch");
  eq(decideStkCallback(pending, parseStkCallback({ junk: true }), CONFIRMED).action, "ignore", "malformed");
  eq(decideStkCallback({ ...pending, status: "completed" }, parseStkCallback(okBody()), CONFIRMED).action, "ignore", "already settled");
});

Deno.test("STK: failure callbacks fail the payment (cannot move money)", () => {
  const cancelled = { Body: { stkCallback: { CheckoutRequestID: pending.checkout_id, ResultCode: 1032, ResultDesc: "Request cancelled by user" } } };
  eq(decideStkCallback(pending, parseStkCallback(cancelled), null), { action: "fail", reason: "Request cancelled by user" }, "cancelled");
  eq(decideStkCallback(pending, parseStkCallback(cancelled), CONFIRMED).action, "defer", "contradiction is deferred");
});

Deno.test("STK reconciliation by query", () => {
  eq(decideStkQueryOnly(pending, CONFIRMED), { action: "complete", reference: pending.checkout_id, amount: 50, phone: null }, "confirmed");
  eq(decideStkQueryOnly(pending, { resultCode: "1037" }).action, "fail", "timeout is final");
  eq(decideStkQueryOnly(pending, { resultCode: null }).action, "defer", "processing");
  eq(decideStkQueryOnly(pending, null).action, "defer", "network");
  eq(decideStkQueryOnly({ ...pending, status: "completed" }, CONFIRMED).action, "ignore", "settled");
});

Deno.test("C2B checks", () => {
  const cfg = { shortcode: "600100", till_number: "5123456" };
  eq(checkC2B({ TransID: "RKTQDM7W6S", TransAmount: "100.00", BusinessShortCode: "600100" }, cfg), { ok: true }, "paybill");
  eq(checkC2B({ TransID: "RKTQDM7W6S", TransAmount: "100", BusinessShortCode: "5123456" }, cfg), { ok: true }, "till");
  eq(checkC2B({ TransID: "RKTQDM7W6S", TransAmount: "100", BusinessShortCode: "999999" }, cfg).ok, false, "other shortcode");
  eq(checkC2B({ TransID: "bad", TransAmount: "100", BusinessShortCode: "600100" }, cfg).ok, false, "bad TransID");
  eq(checkC2B({ TransID: "RKTQDM7W6S", TransAmount: "-1", BusinessShortCode: "600100" }, cfg).ok, false, "negative");
  eq(checkC2B({ TransID: "RKTQDM7W6S", TransAmount: "100", BusinessShortCode: "600100" }, { shortcode: null, till_number: null }).ok, false, "unconfigured tenant");
});

Deno.test("IntaSend: fail closed and verify against provider data", () => {
  const p: PendingPayment = { id: "pay-1", status: "pending", checkout_id: "INV1", expected_amount: 100, amount: 100 };
  const inv = { invoice_id: "INV1", state: "COMPLETE", value: "100.00", currency: "KES", api_ref: "pay-1", account: "254712345678" };
  eq(decideIntasend(p, "INV1", inv).action, "complete", "verified");
  eq(decideIntasend(p, "INV1", undefined).action, "defer", "provider unreachable -> nothing credited");
  eq(decideIntasend(p, "INV2", inv).action, "ignore", "webhook/invoice id mismatch");
  eq(decideIntasend(p, "INV1", { ...inv, api_ref: "someone-else" }).action, "ignore", "api_ref mismatch");
  eq(decideIntasend(p, "INV1", { ...inv, currency: "USD" }).action, "ignore", "currency");
  eq(decideIntasend(p, "INV1", { ...inv, state: "PROCESSING" }).action, "defer", "not complete");
  eq(decideIntasend(p, "INV1", { ...inv, state: "FAILED" }).action, "fail", "failed");
  eq(decideIntasend(null, "INV1", { ...inv, api_ref: "DN001" }).action, "external", "payment link");
});

Deno.test("helpers", () => {
  eq(ipv4InCidrs("196.201.214.200", ["196.201.214.0/24"]), true, "in range");
  eq(ipv4InCidrs("10.0.0.1", ["196.201.214.0/24"]), false, "out of range");
  eq(ipv4InCidrs("not-an-ip", ["0.0.0.0/0"]), false, "garbage");
  eq(timingSafeEqual("abc", "abc") && !timingSafeEqual("abc", "abd") && !timingSafeEqual("abc", "ab"), true, "compare");
});
