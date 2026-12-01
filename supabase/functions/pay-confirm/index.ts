// Daraja C2B Validation + Confirmation: payments made directly to the ISP's Paybill or Till
// (from the M-Pesa menu, or from any Kenyan bank app via "Pay to M-Pesa Paybill").
// URL: /pay-confirm?t=<tenant id>&s=<hmac(tenant id)>&type=validation|confirmation
// Registered per tenant from the admin app (admin-api action "register_c2b").
import { adminClient, json, verify } from "../_shared/util.ts";

const db = adminClient();

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const tenantId = url.searchParams.get("t") ?? "";
  if (!(await verify(tenantId, url.searchParams.get("s")))) return json({ ResultCode: "C2B00016", ResultDesc: "Rejected" });

  const b = await req.json().catch(() => ({}));
  if (url.searchParams.get("type") === "validation") {
    // Accept everything: unknown account numbers land in "Unmatched payments" for manual allocation
    // instead of bouncing the customer's money.
    return json({ ResultCode: "0", ResultDesc: "Accepted" });
  }

  const { error } = await db.rpc("ingest_external_payment", {
    p_tenant: tenantId,
    p_provider: "mpesa_c2b",
    p_reference: b.TransID,
    p_amount: Number(b.TransAmount),
    // Note: for some shortcodes Safaricom masks/hashes MSISDN; matching then relies on BillRefNumber.
    p_phone: b.MSISDN ?? null,
    p_account_ref: b.BillRefNumber ?? "",
    p_payer: [b.FirstName, b.MiddleName, b.LastName].filter(Boolean).join(" ") || null,
    p_raw: b,
  });
  if (error) console.error("ingest c2b", error);
  return json({ ResultCode: 0, ResultDesc: "Accepted" });
});
