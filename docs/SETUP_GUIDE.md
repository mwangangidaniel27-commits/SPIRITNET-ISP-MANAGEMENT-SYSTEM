# Setup guide: from zip to a working lab (VirtualBox) and M-Pesa Till

| Part | Steps | Time |
|---|---|---|
| A. Repo → GitHub | 1–3 | 10 min |
| B. Supabase (database + API) | 4–11 | 30 min |
| C. Admin app | 12–14 | 20 min |
| D. VirtualBox lab: RADIUS VM + MikroTik CHR + test client | 15–27 | 1–2 h |
| E. Daraja: sandbox, then your real Till | 28–38 | sandbox 30 min · go-live days |

---

## What FreeRADIUS is, and why we use it

**RADIUS** (Remote Authentication Dial-In User Service) is the standard protocol routers use to ask a central server three questions, known as **AAA**:

1. **Authentication.** *"User `0712345678` with password `483920` wants to connect. Allow?"*
2. **Authorization.** *"If yes, what are their limits?"* We answer `5M/10M` speed, a session timeout equal to the time left on their package, a data cap, and one device.
3. **Accounting.** The router reports *"session started / still online, 120 MB used / session ended"* every 5 minutes.

**FreeRADIUS** is the free, open-source RADIUS server that most of the world's ISPs and universities run. MikroTik has a built-in RADIUS client for both Hotspot and PPPoE.

How it helps SpiritNet:

| Without RADIUS | With FreeRADIUS (our design) |
|---|---|
| We would push every user into every router through the RouterOS API and keep them in sync. That breaks when a router is offline, and it gets slow with many routers. | Routers hold no user list. They ask FreeRADIUS, which reads **our Supabase database** live, so a payment works on the next login with nothing to sync. |
| Expiry would need a script on each router. | `radcheck`/`radreply` are database views that include only paid-up accounts, so an expired user is rejected automatically. The agent kicks off anyone still online. |
| No reliable usage data. | Accounting gives online users, data used, the "one device" rule and data caps, all in the dashboard. |
| One ISP = one setup. | One FreeRADIUS serves **every ISP and every router**. Each router is identified by its WireGuard IP, so ISPs never see each other's users. This is what makes the SaaS model cheap. |

```
Phone ─wifi─► MikroTik ──(WireGuard tunnel)──► FreeRADIUS ──SQL──► Supabase DB ◄── M-Pesa callbacks
                 ▲                                                     │
                 └────── Disconnect (when expired) ◄── agent ◄─────────┘
```

---

## Part A: Repo → GitHub

1. Unzip `spiritnet-billing.zip`. It already contains a git repo with one commit.
2. Create an **empty private** repo on GitHub, for example `spiritbulb/spiritnet-billing`, without a README.
3. Push it:
   ```bash
   cd spiritnet-billing
   git remote add origin https://github.com/<org>/spiritnet-billing.git
   git push -u origin main
   ```
   GitHub Actions runs CI: database tests, edge function checks, agent tests and the Flutter build check. Fix anything red before the demo.

## Part B: Supabase

4. Go to **supabase.com** and create a new project, for example `spiritnet`. Save the **database password**.
5. Go to **Database → Extensions** and enable **pg_cron**.
6. Collect these values (Project Settings → API / **Connect** button):
   - Project ref: the `xxxx` in `https://xxxx.supabase.co`
   - `anon` public key (for the admin app)
   - **Session pooler** connection string, which looks like `postgresql://postgres.xxxx:[PASSWORD]@aws-0-<region>.pooler.supabase.com:5432/postgres`
7. Install the CLI and push the database. This needs Node 18+:
   ```bash
   npx supabase login
   npx supabase link --project-ref <ref>
   npx supabase db push          # applies supabase/migrations
   ```
8. In **SQL editor**, give FreeRADIUS its own login:
   ```sql
   alter role spiritnet_radius with login password 'Choose-A-Long-Password-123';
   ```
9. Create `supabase/functions/.env` from `.env.example`:
   ```
   CALLBACK_SECRET=<output of: openssl rand -hex 32>
   # optional but recommended in production: Safaricom's callback source ranges (ask Safaricom API support)
   # DARAJA_CALLBACK_CIDRS=x.x.x.x/24,y.y.y.y/24
   RADIUS_PUBLIC_HOST=<filled in at step 19>
   WG_SERVER_PUBLIC_KEY=<filled in at step 19>
   WG_SERVER_PORT=51820
   ```
   You don't set `SUPABASE_URL` or the keys; Supabase injects them automatically.
10. `npx supabase secrets set --env-file supabase/functions/.env`
11. `npx supabase functions deploy`
    Check it: open `https://<ref>.supabase.co/functions/v1/portal-api?action=plans&tenant=test`. You should get `{"error":"Unknown ISP"}`, which means it's working.

## Part C: Admin app

12. Install the Flutter SDK (flutter.dev). Then:
    ```bash
    cd admin_app
    flutter create . --platforms=web,android,windows,linux,macos
    flutter pub get
    flutter run -d chrome --dart-define=SUPABASE_URL=https://<ref>.supabase.co --dart-define=SUPABASE_ANON_KEY=<anon key>
    ```
13. Click **New ISP? Create an account**. For the lab, you can turn off "Confirm email" in Supabase → Authentication → Providers → Email.
14. Create the ISP, for example name `Demo Net` with slug `demo-net`. Six starter packages are created automatically.

## Part D: VirtualBox lab

### Lab layout

```
                      Home router / LAN (internet), e.g. 192.168.1.0/24
             ┌────────────────────┴──────────────────────┐
     [Bridged] RADIUS VM                        [Bridged] ether1 = WAN
     Ubuntu Server 24.04                              MikroTik CHR (RouterOS v7)
     192.168.1.50                              ether2 ── Internal net "hs-lan" ─── Client VM (browser)
     wg0 = 10.255.0.1                          ether3 ── Internal net "pppoe-lan" ── CHR #2 (PPPoE client)
```

Bridged adapters give both VMs a LAN address and internet access, and let the CHR reach the RADIUS VM directly.

### RADIUS VM

15. Create a VM: Ubuntu Server 24.04, 1 CPU, 1–2 GB RAM, 15 GB disk, **Adapter 1 = Bridged**. Install with OpenSSH enabled.
16. Find its IP with `ip a`, for example `192.168.1.50`. Better still, reserve that IP in your home router.
17. Copy the repo to it with `git clone` or `scp`.
18. Run the setup:
    ```bash
    cd spiritnet-billing/radius
    sudo ./setup-server.sh
    ```
    This installs WireGuard, Docker and the firewall, and prints the **WireGuard public key**.
19. Go back to `supabase/functions/.env` on your PC and fill in:
    `RADIUS_PUBLIC_HOST=192.168.1.50` and `WG_SERVER_PUBLIC_KEY=<printed key>`.
    Then run `npx supabase secrets set --env-file supabase/functions/.env` again. No redeploy is needed; secrets apply immediately.
20. Configure and start the RADIUS node:
    ```bash
    cp .env.example .env && nano .env
    # use the *Session pooler* host from step 6, user spiritnet_radius.<ref>, password from step 8
    # LOCAL_TEST_SECRET: any random string (openssl rand -hex 16)
    sudo docker compose up -d --build
    sudo docker compose logs -f     # look for "Ready to process requests" and "radius-agent started"
    ```
    If FreeRADIUS can't connect to the database, check the username: it must be `spiritnet_radius.<project-ref>` on the pooler.

### MikroTik CHR (free RouterOS v7 for VMs)

21. Download **Cloud Hosted Router → VDI image** (v7 stable) from mikrotik.com/download.
22. Create the VM in VirtualBox:
    - Type: **Other / Other/Unknown (64-bit)**, 256–512 MB RAM
    - Disk: "Use an existing virtual hard disk" → the `chr-7.x.vdi`. If it won't boot, move the disk to the IDE controller.
    - Network:
      - Adapter 1: **Bridged** (becomes `ether1`)
      - Adapter 2: **Internal Network `hs-lan`** (becomes `ether2`)
      - Adapter 3: **Internal Network `pppoe-lan`** (becomes `ether3`)
    - Boot it, log in as `admin` with an empty password, and set a new password.
    - The free CHR licence limits each interface to 1 Mbps upload. That's fine for testing. `/system license renew` with a mikrotik.com account gives a 60-day unrestricted trial.
23. Prepare the WAN and bridges in the CHR console, or in Winbox from your PC using the ether1 IP:
    ```
    /ip dhcp-client add interface=ether1 disabled=no
    /interface bridge add name=bridge-hotspot
    /interface bridge add name=bridge-pppoe
    /interface bridge port add bridge=bridge-hotspot interface=ether2
    /interface bridge port add bridge=bridge-pppoe interface=ether3
    /ping 1.1.1.1 count=3
    /ping 192.168.1.50 count=3
    ```
24. In the admin app go to **Routers → Add router** (keep the interfaces `bridge-hotspot` / `bridge-pppoe`), tap the router and copy the command. Paste it into the CHR terminal. It ends with `SpiritNet install finished`. The link is valid for 24 hours; opening the dialog again issues a new one and cancels the old.
25. Verify:
    - CHR: `/interface wireguard peers print` should show `last-handshake` a few seconds ago.
    - CHR: `/ping 10.255.0.1` should reply.
    - RADIUS VM: `sudo wg show` should list the peer `10.255.0.2/32`.
    - Agent logs should show `wg peer added`. FreeRADIUS picks the router up on its first packet (dynamic clients); no restart is needed.
    - Optional, to see RADIUS conversations on the router: `/system logging add topics=radius,debug`, then `/log print follow`.

### Test the hotspot

26. Create a **Client VM**: any desktop Linux live ISO (Lubuntu, Linux Mint), with **Adapter 1 = Internal Network `hs-lan`**. It gets an IP like `10.10.0.10`. Open a browser at `http://neverssl.com` and you'll be redirected to the SpiritNet portal.
    - **Voucher test (no payment needed):** Admin app → Vouchers → Generate 5 × "1 Hour". On the portal open the Voucher tab, enter a code and you're online. Check Dashboard → Online sessions.
    - **Purchase test without M-Pesa:** choose a package, enter any 07… number and tap Pay. The request fails until Daraja is configured, so run query 1 in `supabase/tests/lab_helpers.sql` to simulate the callback, then log in on the portal's Login tab with the username and password the query returns.
    - **Purchase test with Daraja sandbox:** complete Part E steps 28–31 first.

### Test PPPoE

27. In the admin app, go to Customers → Add, then **PPPoE account** (package Home 10Mbps). Then **Record cash** KES 2,000 and the account becomes **active**.
    Create **CHR #2** the same way as step 22, with only Adapter 1 = Internal `pppoe-lan`, then:
    ```
    /interface pppoe-client add interface=ether1 service-name=spiritnet user=<username> password=<password> add-default-route=yes disabled=no
    /interface pppoe-client monitor 0      # status: connected
    ```
    On the main CHR, `/ppp active print` shows the user and `/queue simple print` shows the 5M/10M limit. On the customer in the app, try **Suspend**: the session drops within about 5 seconds. Then run query 3 in `lab_helpers.sql` to watch automatic expiry and disconnect.

## Part E: Daraja (M-Pesa)

### Sandbox (do this now, free)

28. Go to **developer.safaricom.co.ke**, sign up, then **My Apps → Create new app**. Tick **M-Pesa Express (Lipa na M-Pesa Online)** and **C2B**. Copy the **Consumer Key** and **Consumer Secret**.
29. Sandbox test credentials (public, from the Daraja simulator page):
    - Shortcode `174379`. It is a **Paybill**; the sandbox has no Till for STK.
    - Passkey: shown on the M-Pesa Express simulator page as "Passkey". Copy it from there.
30. In the admin app go to **Settings → M-Pesa (Daraja)** and enter:
    - Environment: `sandbox`
    - Type: `paybill`
    - Shortcode: `174379`
    - Your key, secret and the passkey
31. On the captive portal, buy a package with **your own Safaricom number**. The sandbox normally sends a real prompt to your phone, and no money moves. Within a few seconds the portal shows the login and connects. Under Payments it's **Paid**.
    If nothing happens, check Supabase → Edge Functions → `pay-callback` → Logs.

### Your real Till (production go-live)

32. **Get the right numbers.** A Buy Goods Till has several numbers:
    - **Till number:** what customers type.
    - **Store number:** the number used to operate the till.
    - **Head Office (HO) number:** needed for API integration.

    If the till settles to a **bank account**, the store number acts as the HO. If it settles to the **owner's personal M-Pesa**, Safaricom must **upgrade** it to get an HO number. Ask M-Pesa Business support for the "Head Office / Store number for API integration".
33. **Create the go-live user.** On the **M-Pesa Org Portal**, the business administrator creates a user with the **Business Manager** role. Safaricom sends the go-live OTP to that person.
34. **Apply for go-live.** On Daraja, open **Go Live**, choose verification by **Shortcode**, and enter the **HO/Store number**, the organisation name and the Business Manager username. Confirm the OTP and select **M-Pesa Express** and **C2B**. You get **production** Consumer Key/Secret, and Safaricom **emails the production passkey**. This can take from a day to a couple of weeks, so start it early.
35. **Enter the production settings.** In the admin app go to **Settings → M-Pesa** and enter:
    - Environment: `production`
    - Type: `till`
    - Shortcode: the **HO/Store number**
    - Till number: the **till customers pay**
    - The production key, secret and passkey

    STK prompts then go out as Buy Goods: BusinessShortCode = HO/Store, PartyB = Till.
36. **Register the C2B URLs.** Press **Register Paybill/Till C2B URLs** so payments typed straight into the M-Pesa menu are captured too. In production the URLs can only be registered once. To change them later, delete them under Daraja → Self Services → URL Management (or ask Safaricom API support), then register again.
37. **Test with KES 1.** Buy a test package priced at KES 1 on the portal, check it appears as **Paid**, then deactivate that package.
38. **Plan for till limitations.** Direct Till payments carry no account number, so they match customers by **phone number** only. Unmatched ones appear under **Payments → Unmatched → Allocate**. For PPPoE customers who pay manually, a **Paybill** with account numbers is much cleaner. The settings support both: switch Type to `paybill`.

### IntaSend (cards / PesaLink, optional)

In the IntaSend dashboard, complete KYC and copy the publishable and secret keys into Settings → IntaSend. Then set the webhook to the URL shown in Settings, with a challenge string of your choice entered in both places.

---

## Troubleshooting

| Symptom | Check |
|---|---|
| Portal says "Cannot reach payment server" | The walled garden must include `<ref>.supabase.co`. Re-run the install command after changing the ISP's IntaSend settings. |
| Login rejected | Run query 4 in `lab_helpers.sql`. Empty means the account is unpaid or expired, or `nasname` isn't the router's tunnel IP. |
| WireGuard handshake never happens | `RADIUS_PUBLIC_HOST` is wrong, UDP 51820 is blocked, or the RADIUS VM IP changed. |
| Router added but its logins are ignored | Check `radius.nas` has the router's tunnel IP (it is set when the install script is fetched) and the WireGuard handshake is recent. FreeRADIUS caches a router for 10 minutes; `docker compose restart freeradius` forces a reload. |
| STK prompt never arrives (production) | Wrong HO/Store vs Till number, or the passkey is for a different shortcode. Check the `pay-callback` logs and Payments → failure reason. |
| Verbose RADIUS debug | In `docker-compose.yml` change the command to `["freeradius","-X"]`, then run `docker compose up -d` and `docker compose logs -f freeradius`. |
