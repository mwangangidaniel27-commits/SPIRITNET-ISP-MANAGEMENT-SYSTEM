# Architecture

## Components

| Component | Tech | Runs on | Cost to us |
|---|---|---|---|
| Database, Auth, REST, cron | Supabase (Postgres 15, PostgREST, GoTrue, pg_cron) | Supabase cloud | Free tier for pilot, then Pro at $25/mo |
| Business logic | PL/pgSQL functions (`apply_payment`, `expire_accounts`, …) | Postgres | — |
| Webhooks, portal API, installer | Supabase Edge Functions (Deno/TypeScript) | Supabase | included |
| AAA | FreeRADIUS 3.2 + `rlm_sql_postgresql` | small VPS **or the ISP's own server** | ~KES 0–1,000/mo |
| Router link | WireGuard (`10.255.0.0/16`) | VPS ↔ every MikroTik | — |
| Agent | Node 22 (`pg`) | same VPS | — |
| Admin UI | Flutter 3 (web, Android, Windows/macOS/Linux) | Supabase-authenticated client | — |
| Captive portal | Plain HTML/JS served from the router | MikroTik flash | — |

## Key design decisions

**1. RADIUS, not the RouterOS API.** Every serious ISP billing system uses RADIUS for hotspot and PPPoE because it is the router's native AAA. Routers keep working off cached sessions if the cloud blips, and no per-router API credentials are needed. The RouterOS API remains an option later, for things like pushing queue changes.

**2. `radcheck` and `radreply` are views.** They are computed from `service_accounts` and `plans` where `status='active' AND expires_at > now()`. Nothing needs syncing: the moment a payment extends `expires_at`, the next login works, and the moment it lapses, the next login fails. Active sessions are cut by `expire_accounts()`, which pg_cron runs every minute. It queues a RADIUS Disconnect-Request, and the agent delivers it to the router over WireGuard (tested end-to-end with FreeRADIUS and a simulated NAS).

**3. WireGuard per router.** Many Kenyan ISPs sit behind CGNAT or dynamic IPs. Each router dials out to the RADIUS node and gets a stable `10.255.x.y`. That one address is its RADIUS client identity, its tenant identity (`radius.nas` view), and the path for Disconnect/CoA. RADIUS ports are never exposed to the internet.

**4. Multi-tenancy in two layers.**
- App data: every table has `tenant_id`, and Row Level Security uses `is_member(tenant_id, roles)`.
- RADIUS: every auth query filters on `nasname = <packet source IP>`, so a username exists only for routers owned by the same ISP. Covered by `billing_smoke_test.sql`.

**5. Money is handled in SQL, idempotently.** Webhooks call only `complete_payment` / `ingest_external_payment` / `fail_payment`. These are keyed on `(provider, reference)` and wrapped in row locks, so Safaricom retries or duplicate IntaSend events can never double-credit. `apply_payment` resolves what the money is for, in this order:
1. Hotspot intent from the portal: create or extend the hotspot account and SMS the login.
2. Explicit customer (admin STK, allocation).
3. Paybill account number, then PPPoE username, then phone number.
4. Otherwise mark it **unmatched** so finance can allocate it in the app. Money is never bounced.

Account payments go into a **wallet**. `renew_from_balance` renews any account that is expired or due within 3 days whenever the balance covers the package, so partial payments and top-ups work naturally.

**6. Webhook authenticity.**
- Daraja does not sign callbacks, so each callback URL carries an HMAC of the payment ID (or tenant ID for C2B). STK results are also re-checked with the STK Query API.
- IntaSend events must carry the tenant's challenge string, and the invoice is re-fetched from IntaSend before crediting.

**7. Secrets.**
- Gateway credentials sit in `tenant_payment_configs`, which has no SELECT policy. Only edge functions (service role) and the RADIUS role can read it; admins write through `set_payment_config()` and read a non-secret status from `payment_config_status()`. Production should move these to Supabase Vault (roadmap).
- Router WireGuard private keys are hidden from app users with column privileges.

## Payment flows

| Customer action | Path | Matching |
|---|---|---|
| Buys a hotspot package on the portal | `portal-api buy` → Daraja STK (Paybill or Till) or IntaSend STK → `pay-callback` / `intasend-webhook` | payment ID |
| Pays from the M-Pesa menu to the Paybill | Daraja C2B → `pay-confirm` | account number, then username, then phone |
| Pays from a bank app ("Pay to M-Pesa Paybill") | same as above (banks route to the Paybill through M-Pesa) | account number |
| Pays to a Till (Buy Goods) | Daraja C2B → `pay-confirm` | phone only, since tills have no account field; otherwise **unmatched** |
| Card or PesaLink | IntaSend hosted checkout → `intasend-webhook` | payment ID or `api_ref` |
| Cash at the office | Admin app → `record_manual_payment` | chosen customer |
| Staff sends an M-Pesa prompt to a customer | Admin app → `admin-api request_payment` → STK | customer |

**Recommendation to the client:** use a **Paybill** for PPPoE subscribers, because the account number gives exact matching. A Till works well for hotspot sales through STK push, where we initiate the payment and know what it is for.

## Data model (main tables)

- `tenants`, `tenant_members(role)`, `tenant_payment_configs`
- `routers` (identity, tunnel IP, WireGuard keys, RADIUS secret, install token)
- `plans` (service, price, duration, speeds, data cap, devices)
- `customers` (account no., phone, wallet balance) → `service_accounts` (hotspot/PPPoE login, plan, status, expires_at)
- `payments` (provider, status, intent, reference, raw payload), `vouchers`
- `tickets`, `ticket_messages`, `audit_logs`, `coa_queue`, `sms_outbox`
- `radius.radacct`, `radius.radpostauth` (written by FreeRADIUS); views `radius.radcheck`, `radius.radreply`, `radius.nas`
