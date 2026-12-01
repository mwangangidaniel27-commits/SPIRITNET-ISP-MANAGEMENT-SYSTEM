import { SupabaseClient } from "npm:@supabase/supabase-js@2";
import { stkPush } from "./daraja.ts";
import { intasendCheckout, intasendStk } from "./intasend.ts";
import { functionsBase, loadPaymentConfig, sign } from "./util.ts";

export type PayMethod = "mpesa" | "card_bank";

/**
 * Create a pending payment and ask the provider to collect it.
 * - mpesa: STK push via Daraja (or IntaSend if the ISP has no Daraja app)
 * - card_bank: IntaSend hosted checkout (cards, PesaLink bank transfer)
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
  const cfg = await loadPaymentConfig(db, opts.tenantId);
  const useIntasend = opts.method === "card_bank" || cfg.stk_provider === "intasend";

  const { data: pay, error } = await db
    .from("payments")
    .insert({
      tenant_id: opts.tenantId,
      provider: useIntasend ? "intasend" : "mpesa_stk",
      amount: opts.amount,
      phone: opts.phone,
      account_ref: opts.accountRef,
      intent: opts.intent,
      created_by: opts.createdBy ?? null,
    })
    .select("id")
    .single();
  if (error) throw error;

  try {
    if (opts.method === "card_bank") {
      const { url, checkoutId } = await intasendCheckout(cfg, {
        amount: opts.amount,
        apiRef: pay.id,
        phone: opts.phone,
        redirectUrl: opts.redirectUrl,
      });
      await db.from("payments").update({ checkout_id: checkoutId }).eq("id", pay.id);
      return { payment_id: pay.id, checkout_url: url };
    }
    if (useIntasend) {
      const { invoiceId } = await intasendStk(cfg, {
        phone: opts.phone,
        amount: opts.amount,
        apiRef: pay.id,
        narrative: opts.description,
      });
      await db.from("payments").update({ checkout_id: invoiceId }).eq("id", pay.id);
      return { payment_id: pay.id };
    }
    const callbackUrl = `${functionsBase()}/pay-callback?p=${pay.id}&s=${await sign(pay.id)}`;
    const { checkoutRequestId } = await stkPush(cfg, {
      phone: opts.phone,
      amount: opts.amount,
      accountReference: opts.accountRef,
      description: opts.description,
      callbackUrl,
    });
    await db.from("payments").update({ checkout_id: checkoutRequestId }).eq("id", pay.id);
    return { payment_id: pay.id };
  } catch (e) {
    await db.rpc("fail_payment", { p_payment: pay.id, p_reason: String((e as Error).message ?? e) });
    throw e;
  }
}
