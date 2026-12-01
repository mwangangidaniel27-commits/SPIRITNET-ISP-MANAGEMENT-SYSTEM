# MikroTik

The installer is generated per router by the `router-script` edge function, so secrets, tunnel IP, interfaces and walled garden are filled in automatically. `spiritnet-install.example.rsc` shows the output with placeholders.

The admin app shows the command to paste in a Winbox terminal:

```
/tool fetch url="https://<project>.supabase.co/functions/v1/router-script?token=<install token>" dst-path=spiritnet.rsc; :delay 3s; /import file-name=spiritnet.rsc
```

What it configures (RouterOS v7):
- system identity (= NAS-Identifier), timezone and NTP, DNS
- WireGuard `spiritnet-wg` to the RADIUS node; tunnel IP `10.255.x.y`
- `/radius` for hotspot and ppp, incoming CoA/Disconnect on 3799 (allowed only from the tunnel)
- PPPoE server `spiritnet` on `bridge-pppoe`, pool, profile, RADIUS accounting with 5-minute interim updates
- Hotspot on `bridge-hotspot`: address, DHCP, pool, SpiritNet captive portal pages (downloaded to flash), walled garden for the payment API, MAC-cookie re-login
- NAT masquerade for both subscriber networks

Re-running it is safe: every object is tagged `SpiritNet` and recreated.
The captive portal page sources live in `supabase/functions/router-script/portal.ts`.
