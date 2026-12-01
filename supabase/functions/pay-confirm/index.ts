// Daraja C2B Validation + Confirmation: payments made directly to the ISP's Paybill or Till
// (from the M-Pesa menu, or from any Kenyan bank app via "Pay to M-Pesa Paybill").
// URL: /pay-confirm?t=<tenant id>&s=<hmac(tenant id)>&type=validation|confirmation
//
// Safaricom does not sign C2B callbacks, so authenticity is layered:
//   1. HMAC-signed, per-tenant URL (only ever given to Safaricom via Register URL)
//   2. optional source-IP allowlist (env DARAJA_CALLBACK_CIDRS — get the ranges from Safaricom)
//   3. BusinessShortCode must be this tenant's Paybill/Till; TransID and amount validated
//   4. TransID is unique per provider, so replays can never credit twice
// Payments that cannot be matched are kept as "unmatched" for finance to allocate, never bounced.
import { adminClient, callerAllowed, json, loadPaymentConfig, verify } from "../_shared/util.ts";
import { checkC2B } from "../_shared/verify.ts";

const db = adminClient();
const REJECT = { ResultCode: "C2B00016", ResultDesc: "Rejected" };

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const url = new URL(req.url);
  const tenantId = url.searchParams.get("t") ?? "";
  if (!callerAllowed(req, "DARAJA_CALLBACK_CIDRS")) return json(REJECT, 403);
  if (!(await verify(tenantId, url.searchParams.get("s")))) return json(REJECT, 401);

  const b = await req.json().catch(() => ({}));
  let cfg;
  try {
    cfg = await loadPaymentConfig(db, tenantId);
  } catch {
    return json(REJECT);
  }
  const check = checkC2B(b, cfg);

  if (url.searchParams.get("type") === "validation") {
    // Reject only what is clearly not for this ISP; unknown account numbers are accepted
    // and land in "Unmatched payments" rather than bouncing the customer's money.
    return json(check.ok ? { ResultCode: "0", ResultDesc: "Accepted" } : REJECT);
  }

  if (!check.ok) {
    console.warn("pay-confirm rejected", tenantId, check.reason);
    // acknowledge so Safaricom stops retrying a confirmation we will never accept
    return json({ ResultCode: 0, ResultDesc: "Accepted" });
  }

  const { error } = await db.rpc("ingest_external_payment", {
    p_tenant: tenantId,
    p_provider: "mpesa_c2b",
    p_reference: String(b.TransID),
    p_amount: Number(b.TransAmount),
    // For some shortcodes Safaricom masks MSISDN; normalize_phone() then yields NULL and
    // matching relies on BillRefNumber (account number).
    p_phone: b.MSISDN ?? null,
    p_account_ref: b.BillRefNumber ?? "",
    p_payer: [b.FirstName, b.MiddleName, b.LastName].filter(Boolean).join(" ") || null,
    p_raw: b,
  });
  if (error) {
    console.error("ingest c2b", error.message);
    return json({ ResultCode: 1, ResultDesc: "Retry" }, 500); // let Safaricom retry
  }
  return json({ ResultCode: 0, ResultDesc: "Accepted" });
});
