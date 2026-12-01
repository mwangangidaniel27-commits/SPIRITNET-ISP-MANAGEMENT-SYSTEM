import { createClient, SupabaseClient } from "npm:@supabase/supabase-js@2";
import { ipv4InCidrs, timingSafeEqual } from "./verify.ts";

export const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

export function json(body: unknown, status = 200, extra: Record<string, string> = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...corsHeaders, ...extra },
  });
}

export function text(body: string, contentType = "text/plain; charset=utf-8", status = 200) {
  return new Response(body, { status, headers: { "Content-Type": contentType, ...corsHeaders } });
}

export function env(name: string, fallback?: string): string {
  const v = Deno.env.get(name) ?? fallback;
  if (v === undefined) throw new Error(`Missing env ${name}`);
  return v;
}

/** Service-role client: bypasses RLS. Only use inside edge functions. */
export function adminClient(): SupabaseClient {
  return createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
    auth: { persistSession: false },
  });
}

/** Client acting as the calling user (RLS applies). */
export function userClient(req: Request): SupabaseClient {
  return createClient(env("SUPABASE_URL"), env("SUPABASE_ANON_KEY"), {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    auth: { persistSession: false },
  });
}

/** 07XXXXXXXX / +2547XXXXXXXX / 7XXXXXXXX -> 2547XXXXXXXX (also 01XX numbers); null otherwise. */
export function normalizePhone(p: string | null | undefined): string | null {
  if (!p) return null;
  const d = p.replace(/\D/g, "");
  if (/^254[17]\d{8}$/.test(d)) return d;
  if (/^0[17]\d{8}$/.test(d)) return "254" + d.slice(1);
  if (/^[17]\d{8}$/.test(d)) return "254" + d;
  return null;
}

// ---------- HMAC signatures for callback URLs (Daraja callbacks are unauthenticated) ----------
async function hmacKey() {
  return await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(env("CALLBACK_SECRET")),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
}

export async function sign(value: string): Promise<string> {
  const sig = await crypto.subtle.sign("HMAC", await hmacKey(), new TextEncoder().encode(value));
  return Array.from(new Uint8Array(sig)).slice(0, 16).map((b) => b.toString(16).padStart(2, "0")).join("");
}

export async function verify(value: string, sig: string | null): Promise<boolean> {
  if (!sig) return false;
  return timingSafeEqual(await sign(value), sig);
}

export async function sha256Hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

export function randomHex(bytes = 24): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(bytes))).map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Caller IP as seen by Supabase's edge (first x-forwarded-for hop). */
export function clientIp(req: Request): string {
  const xff = req.headers.get("x-forwarded-for");
  if (xff) return xff.split(",")[0].trim();
  return req.headers.get("cf-connecting-ip") ?? req.headers.get("x-real-ip") ?? "unknown";
}

/** DB-backed fixed-window limiter (shared by all edge instances). Fails closed on DB errors. */
export async function allow(db: SupabaseClient, key: string, max: number, windowSeconds: number): Promise<boolean> {
  const { data, error } = await db.rpc("hit_rate_limit", { p_key: key, p_max: max, p_window_seconds: windowSeconds });
  if (error) {
    console.error("rate limit error", error.message);
    return false;
  }
  return data === true;
}

/** Optional source-IP allowlist for provider callbacks (env CSV of CIDRs). Empty = not enforced. */
export function callerAllowed(req: Request, envName: string): boolean {
  const list = (Deno.env.get(envName) ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  if (list.length === 0) return true;
  return ipv4InCidrs(clientIp(req), list);
}

export function functionsBase(): string {
  return env("PUBLIC_FUNCTIONS_URL", `${env("SUPABASE_URL")}/functions/v1`);
}

export type PaymentConfig = {
  tenant_id: string;
  stk_provider: "daraja" | "intasend";
  daraja_env: "sandbox" | "production";
  shortcode_type: "paybill" | "till";
  shortcode: string | null;
  till_number: string | null;
  consumer_key: string | null;
  consumer_secret: string | null;
  passkey: string | null;
  intasend_env: "sandbox" | "live";
  intasend_publishable_key: string | null;
  intasend_secret_key: string | null;
  intasend_webhook_challenge: string | null;
};

export async function loadPaymentConfig(db: SupabaseClient, tenantId: string): Promise<PaymentConfig> {
  const { data, error } = await db.from("tenant_payment_configs").select("*").eq("tenant_id", tenantId).single();
  if (error || !data) throw new Error("Payment gateway not configured for this ISP");
  return data as PaymentConfig;
}
