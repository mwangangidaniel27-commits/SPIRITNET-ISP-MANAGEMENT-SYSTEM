# Deployment (pilot → production)

## 1. Supabase project
1. Create a project in the Supabase region with the lowest latency from Kenya (measure from the client's network before choosing). The free tier is fine for the pilot.
2. Enable the **pg_cron** extension (Database → Extensions).
3. `supabase link --project-ref <ref> && supabase db push`
4. Set the RADIUS role password (SQL editor):
   `alter role spiritnet_radius with login password '<strong>';`
5. Secrets: `supabase secrets set --env-file supabase/functions/.env` (see `.env.example`).
6. Deploy functions: `supabase functions deploy` (the `verify_jwt` flags come from `config.toml`).
7. Auth → URL configuration: add the admin app URL. Turn off public sign-ups once the client's staff accounts exist.

## 2. RADIUS node
This can run on any Ubuntu VPS (1 vCPU / 1 GB) or on **the server the client is preparing now**, as long as it has a public IP or a port-forwarded UDP port.

```bash
git clone <repo> && cd spiritnet-billing/radius
sudo WG_PORT=51820 ./setup-server.sh        # prints the WireGuard server public key
cp .env.example .env                        # use the Supabase *Session pooler* host (IPv4)
docker compose up -d --build
docker compose logs -f
```
Then put `WG_SERVER_PUBLIC_KEY` and `RADIUS_PUBLIC_HOST` into the Supabase secrets and redeploy `router-script`.

> The direct `db.<ref>.supabase.co` host is IPv6-only unless you buy the IPv4 add-on, so FreeRADIUS and the agent must use the Supavisor **session** pooler, port 5432.

## 3. MikroTik (RouterOS v7)
1. In the admin app go to Routers → Add router, then tap it to get the one-line command.
2. Winbox → New Terminal → paste. The script is idempotent: everything it creates is tagged `SpiritNet`.
3. Add the AP or LAN ports to `bridge-hotspot` / `bridge-pppoe`. Point PPPoE CPEs at service name `spiritnet`.
4. Verify: `/interface wireguard peers print` shows a recent handshake, then log in on the hotspot. The router turns "online" in the app after the first accounting packet.

## 4. Payments
- **Daraja:** create an app on developer.safaricom.co.ke and test in the sandbox (shortcode `174379`). Then apply for **Go Live** with the client's Paybill or Till. That needs the business documents and the M-Pesa admin/business-manager credentials. Paste the production keys and passkey into Settings → M-Pesa, then press **Register Paybill/Till C2B URLs**.
- **IntaSend** (cards, PesaLink, or M-Pesa if Daraja is still pending): complete KYC, paste the keys, and set the webhook URL and challenge from Settings.
- **Africa's Talking:** create an app and paste the username and API key. A branded sender ID is optional and is a one-time registration with the networks.

## 5. Admin app
```bash
cd admin_app
flutter create . --platforms=web,android,windows,linux,macos     # once
flutter build web --release --dart-define=SUPABASE_URL=... --dart-define=SUPABASE_ANON_KEY=...
# host build/web on Cloudflare Pages / Netlify / Vercel (free tiers)
flutter build apk --release --dart-define=...                    # Android for field staff
```

## Production checklist
- [ ] Supabase Pro (no pausing, daily backups) with PITR if budget allows
- [ ] Move gateway secrets to Supabase Vault
- [ ] Second RADIUS node (MikroTik accepts several `/radius` entries)
- [ ] Uptime monitoring on the portal API and RADIUS (UptimeRobot / Better Stack free tier)
- [ ] Disable public sign-up; invite staff
- [ ] Data-protection notice on the portal (Kenya Data Protection Act 2019)
