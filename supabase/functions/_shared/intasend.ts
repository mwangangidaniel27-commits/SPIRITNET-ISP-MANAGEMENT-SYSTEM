// IntaSend client — used for (a) M-Pesa STK when the ISP has no Daraja app yet, and
// (b) card + bank (PesaLink) payments through hosted checkout.
// Docs: https://developers.intasend.com  — verify endpoints against current docs before go-live.
import { PaymentConfig } from "./util.ts";
import type { IntasendInvoice } from "./verify.ts";

const BASE = { sandbox: "https://sandbox.intasend.com", live: "https://payment.intasend.com" };

function headers(cfg: PaymentConfig) {
  if (!cfg.intasend_secret_key) throw new Error("IntaSend secret key missing");
  return { Authorization: `Bearer ${cfg.intasend_secret_key}`, "Content-Type": "application/json" };
}

export async function intasendStk(cfg: PaymentConfig, r: { phone: string; amount: number; apiRef: string; narrative: string }) {
  const res = await fetch(`${BASE[cfg.intasend_env]}/api/v1/payment/mpesa-stk-push/`, {
    method: "POST",
    headers: headers(cfg),
    body: JSON.stringify({ amount: Math.ceil(r.amount), phone_number: r.phone, api_ref: r.apiRef, narrative: r.narrative }),
  });
  const out = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(out?.errors?.[0]?.detail ?? out?.detail ?? `IntaSend STK failed (${res.status})`);
  return { invoiceId: out?.invoice?.invoice_id as string };
}

/** Hosted checkout: card, bank/PesaLink, M-Pesa. Returns a URL to redirect the payer to. */
export async function intasendCheckout(
  cfg: PaymentConfig,
  r: { amount: number; apiRef: string; phone?: string; email?: string; redirectUrl?: string },
) {
  const res = await fetch(`${BASE[cfg.intasend_env]}/api/v1/checkout/`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      public_key: cfg.intasend_publishable_key,
      amount: Math.ceil(r.amount),
      currency: "KES",
      api_ref: r.apiRef,
      phone_number: r.phone,
      email: r.email ?? "customer@example.com",
      redirect_url: r.redirectUrl,
    }),
  });
  const out = await res.json().catch(() => ({}));
  if (!res.ok || !out.url) throw new Error(out?.detail ?? `IntaSend checkout failed (${res.status})`);
  return { url: out.url as string, checkoutId: out.id as string };
}

/** Server-side status check: never trust a webhook body alone. Undefined = could not verify. */
export async function intasendStatus(cfg: PaymentConfig, invoiceId: string): Promise<IntasendInvoice | undefined> {
  try {
    const res = await fetch(`${BASE[cfg.intasend_env]}/api/v1/payment/status/`, {
      method: "POST",
      headers: headers(cfg),
      body: JSON.stringify({ invoice_id: invoiceId }),
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) return undefined;
    const out = await res.json().catch(() => ({}));
    return out?.invoice?.invoice_id ? (out.invoice as IntasendInvoice) : undefined;
  } catch {
    return undefined;
  }
}
