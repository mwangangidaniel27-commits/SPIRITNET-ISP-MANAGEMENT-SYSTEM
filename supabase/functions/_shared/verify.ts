// Pure decision logic for payment callbacks. No I/O here, so every rule is unit-tested
// (verify_test.ts). Handlers fetch data, call these, and act on the decision.
// Principle: FAIL CLOSED. A payment is only completed when the provider has confirmed it.

export const MPESA_RECEIPT = /^[A-Z0-9]{10}$/;
export const CHECKOUT_ID = /^ws_CO_[A-Za-z0-9_]{6,64}$/;
export const INTASEND_ID = /^[A-Za-z0-9_-]{4,40}$/;

export type Decision =
  | { action: "complete"; reference: string; amount: number; phone: string | null }
  | { action: "fail"; reason: string }
  | { action: "defer"; reason: string } // leave pending; reconcile later (status poll / timeout job)
  | { action: "ignore"; reason: string }; // not ours / malformed: acknowledge, do nothing

export type PendingPayment = {
  id: string;
  status: string;
  checkout_id: string | null;
  expected_amount: number | null;
  amount: number;
};

// ---------------------------------------------------------------- Daraja STK
export type StkCallback = {
  checkoutId: string;
  resultCode: number;
  resultDesc: string;
  receipt: string | null;
  amount: number | null;
  phone: string | null;
};

export function parseStkCallback(body: unknown): StkCallback | null {
  // deno-lint-ignore no-explicit-any
  const cb = (body as any)?.Body?.stkCallback;
  if (!cb || typeof cb.CheckoutRequestID !== "string") return null;
  const items: Record<string, unknown> = {};
  for (const i of cb.CallbackMetadata?.Item ?? []) if (i && typeof i.Name === "string") items[i.Name] = i.Value;
  const amount = items.Amount === undefined ? null : Number(items.Amount);
  return {
    checkoutId: cb.CheckoutRequestID,
    resultCode: Number(cb.ResultCode),
    resultDesc: String(cb.ResultDesc ?? ""),
    receipt: items.MpesaReceiptNumber === undefined ? null : String(items.MpesaReceiptNumber),
    amount: Number.isFinite(amount) ? amount : null,
    phone: items.PhoneNumber === undefined ? null : String(items.PhoneNumber),
  };
}

/** STK Query result: "0" = paid; known failure codes are final; anything else (incl. errors) = unknown. */
export type StkQueryResult = { resultCode: string | null } | null;
const STK_FINAL_FAILURES = new Set(["1", "1001", "1019", "1025", "1032", "1037", "2001", "9999"]);

export function decideStkCallback(p: PendingPayment, cb: StkCallback | null, q: StkQueryResult): Decision {
  if (!cb) return { action: "ignore", reason: "malformed callback" };
  if (!p.checkout_id || p.checkout_id !== cb.checkoutId) return { action: "ignore", reason: "checkout id mismatch" };
  if (p.status === "completed" || p.status === "unmatched") return { action: "ignore", reason: "already settled" };

  if (cb.resultCode !== 0) {
    // a failure report cannot move money; accept it unless Safaricom says otherwise
    if (q?.resultCode === "0") return { action: "defer", reason: "callback failure contradicts STK query" };
    return { action: "fail", reason: cb.resultDesc || `ResultCode ${cb.resultCode}` };
  }

  // success claimed: every field must check out AND Safaricom must confirm
  if (!cb.receipt || !MPESA_RECEIPT.test(cb.receipt)) return { action: "defer", reason: "invalid receipt in callback" };
  if (cb.amount === null || cb.amount <= 0) return { action: "defer", reason: "missing amount in callback" };
  const expected = p.expected_amount ?? p.amount;
  if (Math.abs(cb.amount - expected) > 0.001) return { action: "defer", reason: `amount mismatch: callback ${cb.amount}, expected ${expected}` };
  if (!q || q.resultCode === null) return { action: "defer", reason: "could not verify with STK query" };
  if (q.resultCode !== "0") return { action: "defer", reason: `STK query says ${q.resultCode}` };
  return { action: "complete", reference: cb.receipt, amount: cb.amount, phone: cb.phone };
}

/** Reconciliation when no callback arrived (portal status poll). STK amounts are fixed by us, so a
 *  confirmed query means exactly the expected amount was paid. The checkout id is a provisional
 *  reference; a later callback upgrades it to the real receipt. */
export function decideStkQueryOnly(p: PendingPayment, q: StkQueryResult): Decision {
  if (p.status !== "pending" && p.status !== "failed") return { action: "ignore", reason: "not pending" };
  if (!p.checkout_id || !CHECKOUT_ID.test(p.checkout_id)) return { action: "ignore", reason: "no checkout id" };
  if (!q || q.resultCode === null) return { action: "defer", reason: "query unavailable" };
  if (q.resultCode === "0") {
    return { action: "complete", reference: p.checkout_id, amount: p.expected_amount ?? p.amount, phone: null };
  }
  if (STK_FINAL_FAILURES.has(q.resultCode)) return { action: "fail", reason: `STK result ${q.resultCode}` };
  return { action: "defer", reason: `STK result ${q.resultCode}` };
}

// ---------------------------------------------------------------- Daraja C2B
export type C2BConfig = { shortcode: string | null; till_number: string | null };

export function checkC2B(body: Record<string, unknown>, cfg: C2BConfig): { ok: true } | { ok: false; reason: string } {
  const transId = String(body.TransID ?? "");
  const amount = Number(body.TransAmount);
  const sc = String(body.BusinessShortCode ?? "");
  if (!MPESA_RECEIPT.test(transId)) return { ok: false, reason: "invalid TransID" };
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000) return { ok: false, reason: "invalid amount" };
  const allowed = [cfg.shortcode, cfg.till_number].filter((x): x is string => !!x);
  if (allowed.length === 0) return { ok: false, reason: "tenant has no shortcode configured" };
  if (!allowed.includes(sc)) return { ok: false, reason: `shortcode ${sc} is not this ISP's` };
  return { ok: true };
}

// ---------------------------------------------------------------- IntaSend
export type IntasendInvoice = {
  invoice_id: string;
  state: string;
  value: string | number;
  currency?: string;
  account?: string;
  api_ref?: string;
};

/** `inv` must come from IntaSend's status API, never from the webhook body. */
export function decideIntasend(
  p: PendingPayment | null,
  webhookInvoiceId: string,
  inv: IntasendInvoice | undefined,
): Decision | { action: "external"; reference: string; amount: number; phone: string | null; accountRef: string } {
  if (!inv) return { action: "defer", reason: "could not verify invoice with IntaSend" };
  if (inv.invoice_id !== webhookInvoiceId || !INTASEND_ID.test(inv.invoice_id)) return { action: "ignore", reason: "invoice id mismatch" };
  if (inv.currency && inv.currency.toUpperCase() !== "KES") return { action: "ignore", reason: `unexpected currency ${inv.currency}` };
  const state = String(inv.state).toUpperCase();
  const value = Number(inv.value);
  if (state === "FAILED") return p ? { action: "fail", reason: "IntaSend: failed" } : { action: "ignore", reason: "failed, unknown payment" };
  if (state !== "COMPLETE") return { action: "defer", reason: `state ${state}` };
  if (!Number.isFinite(value) || value <= 0) return { action: "defer", reason: "invalid value" };
  if (p) {
    if (inv.api_ref !== p.id) return { action: "ignore", reason: "api_ref does not match payment" };
    if (p.status === "completed" || p.status === "unmatched") return { action: "ignore", reason: "already settled" };
    return { action: "complete", reference: inv.invoice_id, amount: value, phone: inv.account ?? null };
  }
  return { action: "external", reference: inv.invoice_id, amount: value, phone: inv.account ?? null, accountRef: inv.api_ref ?? "" };
}

// ---------------------------------------------------------------- misc
export function ipv4InCidrs(ip: string, cidrs: string[]): boolean {
  const toInt = (s: string) => {
    const p = s.split(".").map(Number);
    if (p.length !== 4 || p.some((x) => !Number.isInteger(x) || x < 0 || x > 255)) return null;
    return ((p[0] << 24) >>> 0) + (p[1] << 16) + (p[2] << 8) + p[3];
  };
  const v = toInt(ip);
  if (v === null) return false;
  return cidrs.some((c) => {
    const [base, bitsS] = c.trim().split("/");
    const b = toInt(base);
    const bits = bitsS === undefined ? 32 : Number(bitsS);
    if (b === null || !(bits >= 0 && bits <= 32)) return false;
    const mask = bits === 0 ? 0 : (~0 << (32 - bits)) >>> 0;
    return ((v & mask) >>> 0) === ((b & mask) >>> 0);
  });
}

export function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
