import { SupabaseClient } from "npm:@supabase/supabase-js@2";
import { stkPush, stkQuery } from "./daraja.ts";
import { intasendCheckout, intasendStatus, intasendStk } from "./intasend.ts";
import { functionsBase, loadPaymentConfig, randomHex, sha256Hex, sign } from "./util.ts";
import { decideIntasend, decideStkQueryOnly, PendingPayment } from "./verify.ts";

export type PayMethod = "mpesa" | "card_bank";

/**
 * Create a pending payment and ask the provider to collect it.
 * - mpesa: STK push via Daraja (or IntaSend if the ISP has no Daraja app)
 * - card_bank: IntaSend hosted checkout (cards, PesaLink bank transfer)
 * The expected amount is fixed here, server-side, and never overwritten by callbacks.
 * Returns a one-time claim token: only its holder can later read the hotspot credentials.
 */
export async function startPayment(
  db: SupabaseClient,
  opts: {
    tenantId: string;
    amount: number;
    phone: string;
    method: PayMethod;
    intent: Record<string, unknown>;
    accountRef: string;
    description: string;
    redirectUrl?: string;
    createdBy?: string;
  },
) {
  if (!Number.isFinite(opts.amount) || opts.amount < 1 || opts.amount > 150000) throw new Error("Invalid amount");
  const amount = Math.ceil(opts.amount); // M-Pesa only takes whole shillings
  const cfg = await loadPaymentConfig(db, opts.tenantId);
  const useIntasend = opts.method === "card_bank" || cfg.stk_provider === "intasend";
  const claimToken = randomHex(24);

  const { data: pay, error } = await db
    .from("payments")
    .insert({
      tenant_id: opts.tenantId,
      provider: useIntasend ? "intasend" : "mpesa_stk",
      amount,
      expected_amount: amount,
      phone: opts.phone,
      account_ref: opts.accountRef,
      intent: opts.intent,
      claim_hash: await sha256Hex(claimToken),
      created_by: opts.createdBy ?? null,
    })
    .select("id")
    .single();
  if (error) throw error;

  try {
    if (opts.method === "card_bank") {
      const { url, checkoutId } = await intasendCheckout(cfg, { amount, apiRef: pay.id, phone: opts.phone, redirectUrl: opts.redirectUrl });
      await db.from("payments").update({ checkout_id: checkoutId }).eq("id", pay.id);
      return { payment_id: pay.id, claim_token: claimToken, checkout_url: url };
    }
    if (useIntasend) {
      const { invoiceId } = await intasendStk(cfg, { phone: opts.phone, amount, apiRef: pay.id, narrative: opts.description });
      await db.from("payments").update({ checkout_id: invoiceId }).eq("id", pay.id);
      return { payment_id: pay.id, claim_token: claimToken };
    }
    const callbackUrl = `${functionsBase()}/pay-callback?p=${pay.id}&s=${await sign(pay.id)}`;
    const { checkoutRequestId } = await stkPush(cfg, {
      phone: opts.phone, amount, accountReference: opts.accountRef, description: opts.description, callbackUrl,
    });
    await db.from("payments").update({ checkout_id: checkoutRequestId }).eq("id", pay.id);
    return { payment_id: pay.id, claim_token: claimToken };
  } catch (e) {
    await db.rpc("fail_payment", { p_payment: pay.id, p_reason: String((e as Error).message ?? e) });
    throw e;
  }
}

/**
 * Reconcile a pending payment by asking the provider (used when the callback is late or lost).
 * Throttled per payment; completes only on a positive provider verdict.
 */
export async function reconcilePayment(db: SupabaseClient, paymentId: string): Promise<void> {
  const { data: p } = await db.from("payments")
    .select("id,tenant_id,provider,status,checkout_id,expected_amount,amount,created_at,last_verified_at")
    .eq("id", paymentId).maybeSingle();
  if (!p || p.status !== "pending" || !p.checkout_id) return;
  const age = Date.now() - Date.parse(p.created_at);
  const sinceCheck = p.last_verified_at ? Date.now() - Date.parse(p.last_verified_at) : Infinity;
  if (age < 20_000 || sinceCheck < 10_000) return;
  // claim this verification slot (avoids hammering the provider from many pollers)
  const { data: claimed } = await db.from("payments").update({ last_verified_at: new Date().toISOString() })
    .eq("id", p.id).eq("status", "pending")
    .or(`last_verified_at.is.null,last_verified_at.lt.${new Date(Date.now() - 10_000).toISOString()}`)
    .select("id");
  if (!claimed?.length) return;

  const cfg = await loadPaymentConfig(db, p.tenant_id);
  const pending: PendingPayment = { ...p, expected_amount: p.expected_amount === null ? null : Number(p.expected_amount), amount: Number(p.amount) };
  if (p.provider === "mpesa_stk") {
    const d = decideStkQueryOnly(pending, await stkQuery(cfg, p.checkout_id));
    if (d.action === "complete") {
      await db.rpc("complete_payment", { p_payment: p.id, p_reference: d.reference, p_amount: d.amount, p_raw: { source: "stk_query" } });
    } else if (d.action === "fail") {
      await db.rpc("fail_payment", { p_payment: p.id, p_reason: d.reason });
    }
  } else if (p.provider === "intasend") {
    const d = decideIntasend(pending, p.checkout_id, await intasendStatus(cfg, p.checkout_id));
    if (d.action === "complete") {
      await db.rpc("complete_payment", { p_payment: p.id, p_reference: d.reference, p_amount: d.amount, p_phone: d.phone, p_raw: { source: "intasend_status" } });
    } else if (d.action === "fail") {
      await db.rpc("fail_payment", { p_payment: p.id, p_reason: d.reason });
    }
  }
}
