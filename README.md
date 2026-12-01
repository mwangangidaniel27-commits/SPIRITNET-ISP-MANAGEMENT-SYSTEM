# SpiritNet ISP Billing

Multi-tenant billing and access control for Kenyan ISPs running MikroTik, covering **Hotspot (captive portal, prepaid)** and **PPPoE (home/business, monthly)**. Customers pay by **M-Pesa (STK push, Paybill, Till)**, from **any Kenyan bank** (via Paybill or PesaLink), or by **card**.

Built by Spiritbulb. Status: **prototype / pilot-ready core**.

<img src="docs/img/captive-portal.png" width="300" alt="Captive portal">

```
 Hotspot user ──WiFi──► MikroTik ──WireGuard──► RADIUS node (FreeRADIUS + agent) ──► Supabase Postgres
                         │  captive portal (HTML)                                        ▲
                         └───────────── HTTPS ──► Supabase Edge Functions ───────────────┤
 Safaricom Daraja / IntaSend ──webhooks──────────► (payments, portal API, installer)     │
 ISP staff ──► Flutter admin app (web/Android/desktop) ──────── Supabase Auth + RLS ─────┘
```

## What's in the box

| Area | Where | Notes |
|---|---|---|
| Database, billing engine, RLS | `supabase/migrations` | Multi-tenant. Atomic, idempotent payment handling in SQL. |
| RADIUS integration | `supabase/migrations/*_radius.sql`, `radius/freeradius` | `radcheck`/`radreply` are **views**, so expiry is enforced on the next login with no sync job. |
| Payments | `supabase/functions/pay-callback`, `pay-confirm`, `intasend-webhook` | Daraja STK + C2B (Paybill/Till), IntaSend (cards, PesaLink, M-Pesa). |
| Captive portal + portal API | `supabase/functions/portal-api`, `router-script/portal.ts` | Buy a package with M-Pesa, redeem a voucher, auto-login. |
| MikroTik installer | `supabase/functions/router-script` | One-line `/tool fetch … ; /import …` per router. Sample output: `mikrotik/spiritnet-install.example.rsc`. |
| RADIUS node | `radius/` | Docker Compose: FreeRADIUS 3.2 + Node agent (sends disconnects, syncs WireGuard peers, sends SMS). |
| Admin app | `admin_app/` | Flutter: dashboard, customers, payments, packages, vouchers, routers, support tickets, logs, settings. |
| Docs | `docs/` | Architecture, deployment, pricing and business model, roadmap and risks. |

## Feature checklist (prototype)

- Hotspot: packages by time, speed, data cap and device count; M-Pesa STK purchase from the portal; vouchers; SMS with login details; MAC cookie re-login
- PPPoE: customers with Paybill account numbers, wallet balance, partial payments, auto-renew, expiry SMS reminders, suspend/unsuspend, static IPs
- Payments: STK push (Paybill or Till), direct Paybill/Till (C2B), bank-app "Pay to Paybill", cards and PesaLink via IntaSend, cash entry, unmatched-payment allocation, idempotent webhooks
- Enforcement: expiry every minute (pg_cron) → RADIUS Disconnect over WireGuard; Simultaneous-Use across all of an ISP's routers
- Operations: online sessions, revenue chart, router status, audit trail of every change, SMS and disconnect logs, support tickets with SMS replies
- SaaS: tenant isolation through RLS plus per-router NAS filtering, roles (owner/admin/finance/support), usage-based platform invoice

## Quick start (development)

```bash
# 1. Database + functions (Supabase CLI)
supabase start                       # or link a cloud project: supabase link --project-ref <ref>
supabase db reset                    # applies supabase/migrations
cp supabase/functions/.env.example supabase/functions/.env && supabase functions serve

# 2. Admin app
cd admin_app && flutter create . --platforms=web,android,windows,linux,macos   # generates platform folders once
flutter run -d chrome --dart-define=SUPABASE_URL=http://127.0.0.1:54321 --dart-define=SUPABASE_ANON_KEY=<anon key>

# 3. RADIUS node (on a VPS or the ISP's server)
cd radius && sudo ./setup-server.sh && cp .env.example .env && docker compose up -d --build
```

**Security review status:** [docs/SECURITY_REVIEW.md](docs/SECURITY_REVIEW.md).

**Step-by-step lab (VirtualBox + MikroTik CHR) and Daraja Till go-live:** [docs/SETUP_GUIDE.md](docs/SETUP_GUIDE.md). Production checklist: [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).

## Tests

```bash
psql "$DB" -f supabase/tests/supabase_stubs.sql && for f in supabase/migrations/*.sql; do psql "$DB" -f $f; done
psql "$DB" -f supabase/tests/billing_smoke_test.sql     # billing + RLS assertions
deno test --allow-write supabase/functions/              # installer/portal generator
cd radius/agent && npm test                              # RADIUS Disconnect client
```

CI (`.github/workflows/ci.yml`) runs all of these plus `flutter analyze` and `flutter test` on every push.
