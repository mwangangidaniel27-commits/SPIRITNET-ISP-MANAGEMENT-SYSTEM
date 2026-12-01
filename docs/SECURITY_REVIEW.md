# Security & correctness review: status

This review was implemented as:
- one consolidated migration (`supabase/migrations/20261201000007_hardening.sql`)
- coordinated Edge Function and agent changes
- a larger test suite

The architecture is unchanged.

**Deployment rule (still applies):** no live Supabase, real M-Pesa or customer routers until the CI run on GitHub is green. That run includes `flutter analyze`, which could not run in the build environment.

How each item was verified:
- **SQL**: `supabase/tests/billing_smoke_test.sql`, run in rolled-back transactions as the real roles (`authenticated`, `spiritnet_radius`, service).
- **CONC**: `supabase/tests/concurrency_test.sh`, run in real parallel sessions.
- **DENO**: `supabase/functions/**/_test.ts`, the pure decision logic used by the webhooks.
- **AGENT**: `radius/agent/test/radius.test.mjs`.
- **LIVE**: `radius/agent/test/run_live.sh`, a real FreeRADIUS with simulated routers on the WireGuard range.

## 1. Database security

| Item | Fix | Verified |
|---|---|---|
| Restrict `log_audit()` | No EXECUTE for anon or authenticated. Audit rows come only from triggers and internal functions. | SQL |
| Explicit EXECUTE on every function | Every function in `public` and `radius` is revoked from PUBLIC/anon/authenticated and granted to `service_role`. A short allow-list goes to `authenticated`, and only the `radius.agent_*` functions go to `spiritnet_radius`. Default privileges are revoked for future functions. | SQL (webhook, wallet, expiry and rate-limit functions all denied to staff) |
| Limit `create_tenant()` | Requires a confirmed email. One owned ISP per user unless a `platform_admins` member. Max 20 new ISPs per hour platform-wide. Serialised with an advisory lock. | SQL |
| Hide router secrets | Column privileges: staff cannot read `wg_private_key`, `install_token` or `radius_secret`, and cannot write `tunnel_ip` or keys. Install tokens are re-issued per request and expire after 24 hours. | SQL, DENO |
| Subscriber passwords | No SELECT on `service_accounts.password`. Owners/admins can reveal one through `reveal_account_password()`, which is audited without the value. Owner/admin/support can reset through `reset_account_password()`, which is audited and disconnects the session. | SQL |
| Redact secrets in audit logs | A shared `redact()` covers password, keys, tokens, all gateway secrets including the IntaSend webhook challenge, claim hashes and raw payloads. `set_payment_config` logs field names only. | SQL (searches the audit log for each secret value) |
| Also fixed | Staff can no longer write balances, expiry/status, payments, vouchers, the disconnect queue, or their own plan/trial/active flags. All of those go through RPCs. Deleting an ISP no longer fails on audit logging. | SQL |

## 2. Billing and account lifecycle

| Item | Fix | Verified |
|---|---|---|
| Validate amounts | `expected_amount` is set server-side when the payment is created and is never overwritten. `amount` holds what was received. Hotspot underpayments become *unmatched* and grant no access; overpayments are applied and noted. | SQL, DENO |
| Reject bad references | `valid_reference()` plus a CHECK: M-Pesa receipts are 10 characters `[A-Z0-9]`, IntaSend IDs have their own format. Missing amounts or references raise an error. A receipt reused on a different payment fails that payment. | SQL |
| Plan, tenant and service match | Composite foreign keys `(plan_id, tenant_id, service)`. `extend_account` checks again. Hotspot purchases need an active hotspot plan of the same ISP. | SQL |
| Suspended accounts | `extend_account` refuses them. Renewals skip them but the money is still credited to the wallet. Hotspot purchases on a suspended login become unmatched. Resume only through `set_account_status`. | SQL |
| Wallet renewal is PPPoE-only | `renew_from_balance` filters `service = 'pppoe'` and active plans. | SQL |
| Wallet ledger | `wallet_transactions` records every credit and debit with `balance_after`. Balance is ≥ 0 by CHECK, and a payment can be credited only once (unique index). The ledger sum always equals the balance. | SQL, CONC |
| Concurrency | Row locks in a consistent order (customer, then accounts). Account creation uses `ON CONFLICT`. Expiry runs under an advisory lock. Webhook functions are idempotent. | CONC: 10× duplicate STK callback, 10× duplicate C2B, 5 parallel purchases for one phone, 4 parallel renewals |
| Session expiry | `Session-Timeout` is the exact remaining seconds; the old 60-second minimum is gone. | SQL, LIVE |
| Data-cap period | A `period_started_at` and `data_allowance_bytes` are tracked per period, and stacked purchases add up. Usage from older periods is ignored. Caps over 4 GB use `Mikrotik-Total-Limit-Gigawords` (a numeric-cast bug here was caught by the tests). | SQL, LIVE |

## 3. Payment gateway security

| Item | Fix | Verified |
|---|---|---|
| Daraja fails closed | Completion requires a valid HMAC'd URL, a matching CheckoutRequestID, a valid receipt, an amount equal to the expected amount, **and** a successful STK Query with the ISP's credentials. Otherwise the payment stays pending ("defer"). Lost or late callbacks are reconciled by STK Query from the portal status poll, throttled per payment. | DENO |
| Verify every field | As above. A STK Query reference (`ws_CO_…`) is upgraded to the real receipt when the callback arrives, and the payment is applied only once. | DENO, SQL |
| IntaSend fails closed | The webhook body is only a hint. The invoice is re-fetched from IntaSend, and if that fails the webhook returns 503 so IntaSend retries, crediting nothing. Invoice ID, `api_ref`, currency and state are all checked. The challenge is compared in constant time. | DENO |
| C2B authenticity | HMAC per-tenant URL, an optional source-IP allowlist (`DARAJA_CALLBACK_CIDRS`), BusinessShortCode must belong to that ISP, and TransID and amount are validated. TransID is unique, so replays cannot double-credit. | DENO, CONC |
| Hotspot credential ownership | `buy` returns a one-time claim token, and only its SHA-256 is stored. `status` (now a POST) returns credentials only to the holder. | DENO (portal sends the token) |
| Phone check for account payments | `pay_account` requires the phone registered on the account. Unknown account and wrong phone get the same answer, so accounts can't be enumerated. | Code review |
| Rate limiting | `hit_rate_limit()` is a DB-backed fixed window shared across edge instances and fails closed. Limits apply per phone, IP, tenant, MAC/device (vouchers), payment (status) and account. | SQL |

## 4. RADIUS and network security

| Item | Fix | Verified |
|---|---|---|
| RADIUS role columns | `spiritnet_radius` can read the RADIUS views, write radacct/radpostauth, read `routers(tenant_id, tunnel_ip)`, and call `radius.agent_*`. It has no other table access. | SQL |
| Tenant-isolated simultaneous use | Count and verify queries are both scoped to the tenant of the sending router. | LIVE |
| Source-IP binding | All accounting uses `Packet-Src-IP-Address`, which WireGuard binds per peer, never `NAS-IP-Address`. Updates are limited to the sender's own sessions. | LIVE (router B spoofing router A is rejected) |
| WireGuard key and IP validation | CHECK constraints on keys and the tunnel pool (excluding .0.0, .0.1 and broadcast). The agent validates again before calling `wg` with no shell. Peer-to-peer forwarding is dropped on `wg0`. | SQL, AGENT |
| Duplicate jobs | Leased claims (`FOR UPDATE SKIP LOCKED` plus a lease timeout), unique pending disconnects, SMS dedupe keys, and no overlapping ticks per process. ISPs without SMS configured fail fast instead of hanging. | SQL, AGENT |
| RADIUS response validation | Checks source IP and port, ID, length, attribute TLVs, code (ACK/NAK only) and a constant-time authenticator comparison. | AGENT |
| Docker socket | **Removed.** FreeRADIUS now resolves routers on their first packet (dynamic clients), so it never needs restarting. The agent runs read-only with `no-new-privileges` and only `NET_ADMIN`. | LIVE (router added at runtime works) |

## 5. Vouchers and account consistency

| Item | Fix | Verified |
|---|---|---|
| Secure randomness | `random_code()` and `random_digits()` use `gen_random_bytes`, unbiased over a 32-character alphabet. | SQL |
| Length and collisions | 8–16 characters (default 10), always at least one letter so they can't collide with phone logins, retried on collision, at most 1,000 per batch, and a CHECK on format. Lost batches can be voided. | SQL |
| Tenant consistency | Composite foreign keys across customers, plans, accounts, vouchers, payments, tickets/messages and the disconnect queue. | SQL |
| Ambiguous matching | Account numbers are unique case-insensitively. Username matching must resolve to one customer. A phone shared by several customers is marked unmatched as ambiguous. | SQL |

## 6. Test results (this build)

```
ALL BILLING & SECURITY TESTS PASSED        (SQL, 9 sections, 134 assertions)
ALL CONCURRENCY TESTS PASSED               (4 parallel scenarios)
deno: 14 passed | 0 failed                 (verification + generator)
agent: 5 passed | 0 failed
ALL 11 LIVE RADIUS TESTS PASSED            (real FreeRADIUS, simulated routers)
```

## Remaining before go-live

1. **Flutter:** `flutter analyze` has not been run (no SDK in the build environment). CI runs it on first push.
2. **Secrets at rest:** gateway credentials are locked down but stored in plain columns. Move them to Supabase Vault (roadmap).
3. **`DARAJA_CALLBACK_CIDRS`:** get Safaricom's official callback IP ranges and set them. Until then, protection relies on the HMAC'd URLs, shortcode checks and STK Query.
4. **Captive portal:** login is still HTTP-PAP on the hotspot LAN. CHAP is next on the roadmap.
5. **Sandbox run:** do one end-to-end run on Daraja sandbox and one router before real money.
