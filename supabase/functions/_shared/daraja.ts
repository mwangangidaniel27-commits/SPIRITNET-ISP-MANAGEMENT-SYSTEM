// Safaricom Daraja (M-Pesa) client: OAuth, STK Push (Lipa na M-Pesa Online), C2B URL registration.
// Docs: https://developer.safaricom.co.ke
// NOTE: Safaricom rejects C2B callback URLs that contain words like "mpesa", "safaricom", "sql", "exec",
// which is why our function routes are named pay-callback / pay-confirm.
import { PaymentConfig } from "./util.ts";
import type { StkQueryResult } from "./verify.ts";

const BASE = { sandbox: "https://sandbox.safaricom.co.ke", production: "https://api.safaricom.co.ke" };

const tokenCache = new Map<string, { token: string; exp: number }>();

export async function darajaToken(cfg: PaymentConfig): Promise<string> {
  if (!cfg.consumer_key || !cfg.consumer_secret) throw new Error("Daraja consumer key/secret missing");
  const cacheKey = `${cfg.daraja_env}:${cfg.consumer_key}`;
  const hit = tokenCache.get(cacheKey);
  if (hit && hit.exp > Date.now()) return hit.token;
  const res = await fetch(`${BASE[cfg.daraja_env]}/oauth/v1/generate?grant_type=client_credentials`, {
    headers: { Authorization: "Basic " + btoa(`${cfg.consumer_key}:${cfg.consumer_secret}`) },
  });
  if (!res.ok) throw new Error(`Daraja auth failed: ${res.status} ${await res.text()}`);
  const body = await res.json();
  tokenCache.set(cacheKey, { token: body.access_token, exp: Date.now() + (Number(body.expires_in ?? 3599) - 60) * 1000 });
  return body.access_token;
}

/** yyyyMMddHHmmss in East Africa Time */
export function darajaTimestamp(d = new Date()): string {
  const eat = new Date(d.getTime() + 3 * 3600 * 1000);
  return eat.toISOString().replace(/[-:TZ]/g, "").slice(0, 14);
}

export type StkRequest = {
  phone: string; // 2547XXXXXXXX
  amount: number;
  accountReference: string; // max 12 chars
  description: string; // max 13 chars
  callbackUrl: string;
};

export async function stkPush(cfg: PaymentConfig, r: StkRequest) {
  if (!cfg.shortcode || !cfg.passkey) throw new Error("Daraja shortcode/passkey missing");
  const ts = darajaTimestamp();
  const isTill = cfg.shortcode_type === "till";
  const body = {
    BusinessShortCode: cfg.shortcode, // Paybill, or the Head Office/Store number for tills
    Password: btoa(`${cfg.shortcode}${cfg.passkey}${ts}`),
    Timestamp: ts,
    TransactionType: isTill ? "CustomerBuyGoodsOnline" : "CustomerPayBillOnline",
    Amount: Math.ceil(r.amount),
    PartyA: r.phone,
    PartyB: isTill ? (cfg.till_number ?? cfg.shortcode) : cfg.shortcode,
    PhoneNumber: r.phone,
    CallBackURL: r.callbackUrl,
    AccountReference: r.accountReference.slice(0, 12),
    TransactionDesc: r.description.slice(0, 13),
  };
  const res = await fetch(`${BASE[cfg.daraja_env]}/mpesa/stkpush/v1/processrequest`, {
    method: "POST",
    headers: { Authorization: `Bearer ${await darajaToken(cfg)}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const out = await res.json().catch(() => ({}));
  if (!res.ok || out.ResponseCode !== "0") {
    throw new Error(out.errorMessage ?? out.ResponseDescription ?? `STK push failed (${res.status})`);
  }
  return { checkoutRequestId: out.CheckoutRequestID as string, merchantRequestId: out.MerchantRequestID as string };
}

/** Query a pending STK request. Returns null when Safaricom could not be reached or gave no verdict
 *  (callers must then NOT complete the payment). */
export async function stkQuery(cfg: PaymentConfig, checkoutRequestId: string): Promise<StkQueryResult> {
  try {
    const ts = darajaTimestamp();
    const res = await fetch(`${BASE[cfg.daraja_env]}/mpesa/stkpushquery/v1/query`, {
      method: "POST",
      headers: { Authorization: `Bearer ${await darajaToken(cfg)}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        BusinessShortCode: cfg.shortcode,
        Password: btoa(`${cfg.shortcode}${cfg.passkey}${ts}`),
        Timestamp: ts,
        CheckoutRequestID: checkoutRequestId,
      }),
      signal: AbortSignal.timeout(8000),
    });
    const out = await res.json().catch(() => ({}));
    // "The transaction is being processed" comes back as an errorCode: no verdict yet
    if (out?.ResultCode === undefined || out?.ResultCode === null) return { resultCode: null };
    return { resultCode: String(out.ResultCode) };
  } catch (e) {
    console.warn("stk query failed", (e as Error).message);
    return null;
  }
}

/** Register C2B confirmation/validation URLs so direct Paybill/Till payments reach us. */
export async function registerC2B(cfg: PaymentConfig, confirmationUrl: string, validationUrl: string) {
  const res = await fetch(`${BASE[cfg.daraja_env]}/mpesa/c2b/v1/registerurl`, {
    method: "POST",
    headers: { Authorization: `Bearer ${await darajaToken(cfg)}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      // Paybill: the paybill number. Till: the Head Office / Store number (not the till number customers see).
      ShortCode: cfg.shortcode,
      ResponseType: "Completed", // if our validation URL is unreachable, Safaricom completes the payment anyway
      ConfirmationURL: confirmationUrl,
      ValidationURL: validationUrl,
    }),
  });
  return { ok: res.ok, body: await res.json().catch(() => ({})) };
}
