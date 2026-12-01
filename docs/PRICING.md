# Pricing & business model

*Prices checked Dec 2026. FX assumption: USD 1 ≈ KES 130. Re-check before quoting.*

## 1. What it costs Spiritbulb to run

| Item | Pilot | Production | Notes |
|---|---|---|---|
| Supabase | KES 0 (Free) | ~KES 3,250/mo (Pro, $25) | Pro includes $10 of compute credit, enough for one Micro instance. One Pro org can host **all** tenants. |
| RADIUS VPS (1 vCPU/1 GB) | KES 0 if we use the client's server | ~KES 800–1,300/mo | Hetzner, DigitalOcean, Contabo, or a Kenyan host. A second node for HA later. |
| Admin web hosting | KES 0 | KES 0 | Cloudflare Pages / Netlify free tier |
| Domain (.co.ke) + email | ~KES 125/mo | ~KES 125/mo | |
| Monitoring, CI | KES 0 | KES 0 | GitHub Actions and UptimeRobot free tiers |
| Google Play developer (if shipping the Android app) | — | $25 once | |
| **Fixed total** | **≈ KES 125/mo** | **≈ KES 4,500/mo** | Shared by all ISPs on the platform |

Pass-through costs (the **ISP** pays these, not Spiritbulb):
- Safaricom Buy Goods (Till): free for the merchant up to KES 500, then 0.55%, capped at KES 200 (tariff from 7 Aug 2026, announced for 90 days, so re-check). Paybill tariffs are negotiated per Paybill.
- IntaSend: 1% on M-Pesa collections. Card and bank rates follow IntaSend's schedule.
- SMS (Africa's Talking): ~KES 0.4–0.8 per SMS. Each ISP uses its own AT account, or we resell with a margin.

Our real cost is **engineering and support time**, which the pricing below must recover.

## 2. Market reference (Kenya, 2026)

| Vendor | Hotspot | PPPoE | Minimum |
|---|---|---|---|
| Centipid | 3% of hotspot revenue | KES 25 → 15 /user/mo by volume | KES 500/mo |
| NasRadius | 4% (capped KES 3,000) | KES 30 /user/mo | — |
| iKonnect | 2.5% | KES 20 /client/mo, or flat KES 10,000 | + KES 1,500 onboarding |
| Wispman | KES 13 per hotspot user/mo | — | KES 1,500–2,000 |

## 3. Proposed SpiritNet pricing (SaaS lease)

| Line | Price |
|---|---|
| **Onboarding** (router install, portal branding, Daraja go-live paperwork, data import) | **KES 15,000 one-time** (waived or 50% off for the launch client) |
| **Hotspot** | **2.5% of hotspot revenue collected through the platform** |
| **PPPoE** | **KES 20 per active user/mo** (≤500) · KES 15 (501–2,000) · KES 10 (>2,000) |
| Minimum / cap | KES 1,000/mo minimum · KES 25,000/mo cap (the "flat" plan for big ISPs) |
| SMS bundle (optional) | resold at KES 1.00/SMS, or bring your own Africa's Talking account |
| Extra on-site router work | KES 3,000 per router visit (Nairobi) |
| Trial | 14 days free on the platform fee |

This is already implemented as `platform_invoice()` and shown to each ISP in Settings, so billing the ISP is automatic and transparent.

**Why these numbers:** they match iKonnect and undercut Centipid and NasRadius, so the client never feels overcharged, and revenue grows with the ISP's own revenue.

## 4. Unit economics

| Example ISP | Hotspot revenue/mo | Active PPPoE | Our fee/mo |
|---|---|---|---|
| Small (1 site) | KES 60,000 | 50 | 1,500 + 1,000 = **KES 2,500** |
| Typical | KES 150,000 | 200 | 3,750 + 4,000 = **KES 7,750** |
| Growing | KES 400,000 | 800 | 10,000 + 12,000 = **KES 22,000** |

- **Break-even on tools:** one "typical" ISP covers the full production stack (≈ KES 4,500) by itself.
- **10 typical ISPs** ≈ KES 77,500/mo MRR against ≈ KES 6,000/mo infrastructure (adding a second RADIUS node), which leaves 90%+ gross margin to fund support and development.
- The marginal cost of another tenant is close to zero until roughly 20–30k subscribers in total, at which point Supabase compute moves up a size (~$15–60/mo).

## 5. Alternative for this client: dedicated deployment

If the client wants their own instance and branding (no "Powered by SpiritNet"):
- One-time: **KES 120,000–180,000** (setup, white-label, data migration, training)
- Monthly: **KES 8,000–12,000** (hosting on their own Supabase and VPS at cost, updates, support SLA)

We recommend SaaS. It costs the client less upfront, and every improvement we build for them becomes product we can sell to the next ISP.
