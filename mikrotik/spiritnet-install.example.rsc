# ===================================================================
# SpiritNet ISP Billing - MikroTik installer
# Router : Kasarani POP (snr-demo-01)   ISP: Demo Net
# Generated <timestamp>
# Requires RouterOS v7.x. Safe to re-run: every object it creates is tagged "SpiritNet"
# and removed/recreated. Add your LAN/AP ports to the bridges below afterwards.
# ===================================================================
:log info "SpiritNet: install started"
/system identity set name="snr-demo-01"
/system clock set time-zone-name=Africa/Nairobi
/system ntp client set enabled=yes servers=time.google.com,pool.ntp.org
/ip dns set allow-remote-requests=yes servers=1.1.1.1,8.8.8.8

# --- service bridges (created only if missing) ---
:if ([:len [/interface find name="bridge-hotspot"]] = 0) do={ /interface bridge add name="bridge-hotspot" comment="SpiritNet hotspot" }
:if ([:len [/interface find name="bridge-pppoe"]] = 0) do={ /interface bridge add name="bridge-pppoe" comment="SpiritNet PPPoE" }

# --- WireGuard tunnel to SpiritNet RADIUS (gives the router a stable identity behind NAT/CGNAT) ---
/interface wireguard peers remove [find comment="SpiritNet RADIUS"]
/interface wireguard remove [find name="spiritnet-wg"]
/interface wireguard add name="spiritnet-wg" listen-port=13231 mtu=1420 private-key="<ROUTER_WG_PRIVATE_KEY>" comment="SpiritNet"
/interface wireguard peers add interface="spiritnet-wg" public-key="<SERVER_WG_PUBLIC_KEY>" endpoint-address=radius.example.com endpoint-port=51820 allowed-address=10.255.0.1/32 persistent-keepalive=25s comment="SpiritNet RADIUS"
/ip address remove [find comment="SpiritNet tunnel"]
/ip address add address=10.255.0.2/16 interface="spiritnet-wg" comment="SpiritNet tunnel"

# --- RADIUS (auth + accounting) and CoA/Disconnect from the server ---
/radius remove [find comment="SpiritNet"]
/radius add service=hotspot,ppp address=10.255.0.1 secret="<RADIUS_SECRET>" src-address=10.255.0.2 timeout=3s comment="SpiritNet"
/radius incoming set accept=yes port=3799
/ip firewall filter remove [find comment="SpiritNet CoA"]
:if ([:len [/ip firewall filter find]] > 0) do={ /ip firewall filter add chain=input protocol=udp dst-port=3799 in-interface="spiritnet-wg" action=accept comment="SpiritNet CoA" place-before=0 } else={ /ip firewall filter add chain=input protocol=udp dst-port=3799 in-interface="spiritnet-wg" action=accept comment="SpiritNet CoA" }
/ip firewall nat remove [find comment="SpiritNet"]

# --- PPPoE server (10.20.0.0/22) ---
/ip firewall nat add chain=srcnat src-address=10.20.0.0/22 action=masquerade comment="SpiritNet"
/interface pppoe-server server remove [find service-name="spiritnet"]
/ppp profile remove [find name="spiritnet"]
/ip pool remove [find name="spiritnet-pppoe"]
/ip pool add name="spiritnet-pppoe" ranges=10.20.0.10-10.20.3.254
/ppp profile add name="spiritnet" local-address=10.20.0.1 remote-address="spiritnet-pppoe" dns-server=10.20.0.1 only-one=yes change-tcp-mss=yes use-encryption=no
/interface pppoe-server server add service-name="spiritnet" interface="bridge-pppoe" default-profile="spiritnet" authentication=pap,chap,mschap2 one-session-per-host=yes keepalive-timeout=30 disabled=no
/ppp aaa set use-radius=yes accounting=yes interim-update=5m

# --- Hotspot (10.10.0.0/22) ---
/ip firewall nat add chain=srcnat src-address=10.10.0.0/22 action=masquerade comment="SpiritNet"
/ip hotspot remove [find name="spiritnet"]
/ip hotspot profile remove [find name="spiritnet"]
/ip dhcp-server remove [find name="spiritnet-hs"]
/ip dhcp-server network remove [find comment="SpiritNet hotspot"]
/ip pool remove [find name="spiritnet-hs"]
/ip address remove [find comment="SpiritNet hotspot"]
/ip address add address=10.10.0.1/22 interface="bridge-hotspot" comment="SpiritNet hotspot"
/ip pool add name="spiritnet-hs" ranges=10.10.0.10-10.10.3.254
/ip dhcp-server add name="spiritnet-hs" interface="bridge-hotspot" address-pool="spiritnet-hs" lease-time=1h disabled=no
/ip dhcp-server network add address=10.10.0.0/22 gateway=10.10.0.1 dns-server=10.10.0.1 comment="SpiritNet hotspot"

# captive portal pages (stored in flash/ on devices that have it)
{
  :local base ""
  :if ([:len [/file find name="flash"]] > 0) do={ :set base "flash/" }
  :if ([:len [/file find name=($base . "spiritnet-portal")]] = 0) do={ /file add name=($base . "spiritnet-portal") type=directory }
  :foreach f in={"login.html";"alogin.html";"status.html";"logout.html";"error.html";"redirect.html";"rlogin.html"} do={
    /tool fetch url=("https://<project>.supabase.co/functions/v1/router-script?token=0123456789<RADIUS_SECRET>23" . "&file=" . $f) dst-path=($base . "spiritnet-portal/" . $f)
  }
  /ip hotspot profile add name="spiritnet" hotspot-address=10.10.0.1 dns-name="demo-net.wifi" html-directory=($base . "spiritnet-portal") login-by=http-pap,cookie,mac-cookie http-cookie-lifetime=1d use-radius=yes radius-accounting=yes radius-interim-update=5m nas-port-type=wireless-802.11
}
/ip hotspot add name="spiritnet" interface="bridge-hotspot" address-pool="spiritnet-hs" profile="spiritnet" addresses-per-mac=2 disabled=no
/ip hotspot walled-garden remove [find comment="SpiritNet"]
/ip hotspot walled-garden ip remove [find comment="SpiritNet"]
/ip hotspot walled-garden add dst-host="<project>.supabase.co" comment="SpiritNet"
/ip hotspot walled-garden ip add dst-host="<project>.supabase.co" action=accept comment="SpiritNet"

/file remove [find name="spiritnet.rsc"]
:log info "SpiritNet: install finished"
:put "SpiritNet install finished. Tunnel 10.255.0.2 -> RADIUS 10.255.0.1. Check /interface wireguard peers for a recent handshake."
