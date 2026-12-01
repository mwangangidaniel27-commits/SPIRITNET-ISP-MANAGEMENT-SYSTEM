# Roadmap, timeline & requirements review

## Requirement scrutiny (read before signing the contract)

| Requirement as stated | Reality / what we do | Action for client |
|---|---|---|
| "Receive payments from Safaricom till" | Supported through STK push to a Till (`CustomerBuyGoodsOnline`) and C2B. **But Buy Goods has no account-number field**, so direct Till payments can only be matched by phone number. Unknown payers land in *Unmatched payments*. | Use a **Paybill** for PPPoE billing. Keep the Till for hotspot STK. |
| "All Kenyan banks" | No single API covers every bank. All major bank apps can **"Pay to M-Pesa Paybill"**, which reaches us through Daraja C2B with the account number. Interbank transfers via **PesaLink** and **cards** go through IntaSend. | Get a Paybill and open an IntaSend account (KYC). |
| Daraja production access | Safaricom must approve Go-Live per shortcode. This is the main external dependency. | Provide the business documents and M-Pesa org-portal access early. |
| Safaricom C2B data | For some shortcodes Safaricom masks the payer's MSISDN, so phone-based matching may not work. Account-number matching always works. | — |
| MikroTik install script | Done: a one-line `/tool fetch` + `/import`, RouterOS **v7 only** (WireGuard). | Upgrade v6 routers to v7. |
| Router "being configured in a server" | If that server has a public IP, the RADIUS node can run there (saves the VPS cost). | Share the specs and public IP/port. |
| User accounts, support, logs | Staff roles, tickets with SMS replies, full audit log, SMS and disconnect logs. A customer self-service portal is on the roadmap. | — |
| Licensing and compliance | Communications Authority licensing is the ISP's responsibility. Under the Kenya Data Protection Act 2019 we act as a *data processor*, so we need a DPA with the client and should check ODPC registration with counsel. | Sign a data processing agreement. |

## Timeline

| When | Milestone |
|---|---|
| **Now** | Prototype (this repo): billing engine, RADIUS, installer, captive portal, admin app. Core verified by automated tests and a live FreeRADIUS run. |
| **Week 1** (days 1–5) | Deploy Supabase + RADIUS node, install on the client's router, hotspot live with **sandbox** M-Pesa, staff trained on the admin app. Client starts Daraja Go-Live and IntaSend KYC. |
| **Week 2** (days 6–10) | Production M-Pesa keys (depends on Safaricom), PPPoE customers imported from CSV, SMS live. **Trial starts: 1 site, real customers.** |
| Weeks 3–4 | Trial fixes; CHAP login on the portal; reports and exports; staff invitations; Vault for secrets; second RADIUS node. |
| Weeks 5–6 | Production sign-off. Onboard the 2nd ISP (SaaS). |

**Answer to "how long before trial":** about **10 working days** from the day we get the server access and Paybill/Till details. Hotspot can run on sandbox payments within the first week. Real-money trial depends mainly on Safaricom's Go-Live approval.

## Backlog (priority order)
1. Customer self-service web page: view balance and expiry, pay, open tickets (reuses `portal-api pay_account`)
2. CHAP (MD5) login on the captive portal, so passwords never cross the LAN in clear text
3. Staff invitations (edge function using the auth admin API) and a team page
4. CSV import/export: customers, payments; monthly statements as PDF
5. FUP: reduced speed after the cap instead of a hard cut (CoA with a new `Mikrotik-Rate-Limit`)
6. Router health: RouterOS API pull of CPU, uptime and interface stats; offline alerts by SMS
7. Automatic platform invoicing of ISPs (STK to the ISP owner on the 1st of the month)
8. HA: second RADIUS node, read replica, DB backups to object storage
9. Customer Android app (Flutter), and USSD purchase via Africa's Talking
