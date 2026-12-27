// RouterOS v7 install script generator.
// Values are inlined (not :local variables) because /import runs each line separately.

export type RouterInfo = {
  name: string;
  identity: string;
  tenantName: string;
  tenantSlug: string;
  tunnelIp: string;
  wgPrivateKey: string;
  radiusSecret: string;
  hotspotInterface: string;
  pppoeInterface: string;
  hotspotNetwork: string; // e.g. 10.10.0.0/22
  pppoeNetwork: string;
  enableHotspot: boolean;
  enablePppoe: boolean;
};

export type ServerInfo = {
  wgEndpoint: string; // public IP / DNS of the RADIUS server
  wgPort: number;
  wgPublicKey: string;
  portalUrl: string; // router-script URL incl. token, used to fetch portal files
  walledGarden: string[]; // hostnames the captive portal must reach before login
};

/** 10.10.0.0/22 -> {gw:"10.10.0.1", prefix:22, first:"10.10.0.10", last:"10.10.3.254"} */
export function netInfo(cidr: string) {
  const [ip, p] = cidr.split("/");
  const prefix = Number(p);
  const n = ip.split(".").reduce((a, o) => (a << 8) + Number(o), 0) >>> 0;
  const size = 2 ** (32 - prefix);
  const base = (n & ~(size - 1)) >>> 0;
  const toIp = (x: number) => [24, 16, 8, 0].map((s) => (x >>> s) & 255).join(".");
  return { network: toIp(base), gw: toIp(base + 1), prefix, first: toIp(base + 10), last: toIp(base + size - 2) };
}

// RouterOS string literal: escape \ " and $ (otherwise "$var" / "$[cmd]" would be expanded)
export const q = (s: string) => `"${s.replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\$/g, "\\$").replace(/[\r\n]/g, " ")}"`;
// text placed in # comments must not contain line breaks (would start a new command)
const c = (s: string) => s.replace(/[^\x20-\x7E]/g, " ").slice(0, 80);
const SAFE_IFACE = /^[A-Za-z0-9._-]{1,32}$/;
const SAFE_IP = /^\d{1,3}(\.\d{1,3}){3}$/;
const SAFE_HOST = /^[A-Za-z0-9.-]{1,253}$/;
const WG_KEY = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$/;
const SAFE_SLUG = /^[a-z0-9-]{3,32}$/;

export function buildInstallScript(r: RouterInfo, s: ServerInfo): string {
  // defence in depth: the DB already enforces these, refuse to emit a script if anything is off
  const bad = (cond: boolean, what: string) => { if (cond) throw new Error(`refusing to generate script: invalid ${what}`); };
  bad(!SAFE_IFACE.test(r.hotspotInterface) || !SAFE_IFACE.test(r.pppoeInterface), "interface name");
  bad(!SAFE_IP.test(r.tunnelIp) || !r.tunnelIp.startsWith("10.255."), "tunnel ip");
  bad(!WG_KEY.test(r.wgPrivateKey) || !WG_KEY.test(s.wgPublicKey), "wireguard key");
  bad(!/^[A-Za-z0-9]{16,64}$/.test(r.radiusSecret), "radius secret");
  bad(!SAFE_HOST.test(s.wgEndpoint) || !Number.isInteger(s.wgPort), "server endpoint");
  bad(!SAFE_SLUG.test(r.tenantSlug), "tenant slug");
  bad(!/^[a-z0-9-]{3,63}$/.test(r.identity), "identity");
  bad(s.walledGarden.some((h) => !/^[A-Za-z0-9.*-]{1,253}$/.test(h)), "walled garden host");
  const hs = netInfo(r.hotspotNetwork);
  const pp = netInfo(r.pppoeNetwork);
  const L: string[] = [];
  const add = (...x: string[]) => L.push(...x);

  add(
    `# ===================================================================`,
    `# SpiritNet ISP Billing - MikroTik installer`,
    `# Router : ${c(r.name)} (${r.identity})   ISP: ${c(r.tenantName)}`,
    `# Generated ${new Date().toISOString()}`,
    `# Requires RouterOS v7.x. Safe to re-run: every object it creates is tagged "SpiritNet"`,
    `# and removed/recreated. Add your LAN/AP ports to the bridges below afterwards.`,
    `# ===================================================================`,
    `:log info "SpiritNet: install started"`,
    `/system identity set name=${q(r.identity)}`,
    `/system clock set time-zone-name=Africa/Nairobi`,
    `/system ntp client set enabled=yes servers=time.google.com,pool.ntp.org`,
    `/ip dns set allow-remote-requests=yes servers=1.1.1.1,8.8.8.8`,
    ``,
    `# --- service bridges (created only if missing) ---`,
  );
  if (r.enableHotspot) add(`:if ([:len [/interface find name=${q(r.hotspotInterface)}]] = 0) do={ /interface bridge add name=${q(r.hotspotInterface)} comment="SpiritNet hotspot" }`);
  if (r.enablePppoe) add(`:if ([:len [/interface find name=${q(r.pppoeInterface)}]] = 0) do={ /interface bridge add name=${q(r.pppoeInterface)} comment="SpiritNet PPPoE" }`);

  add(
    ``,
    `# --- WireGuard tunnel to SpiritNet RADIUS (gives the router a stable identity behind NAT/CGNAT) ---`,
    `/interface wireguard peers remove [find comment="SpiritNet RADIUS"]`,
    `/interface wireguard remove [find name="spiritnet-wg"]`,
    `/interface wireguard add name="spiritnet-wg" listen-port=13231 mtu=1420 private-key=${q(r.wgPrivateKey)} comment="SpiritNet"`,
    `/interface wireguard peers add interface="spiritnet-wg" public-key=${q(s.wgPublicKey)} endpoint-address=${s.wgEndpoint} endpoint-port=${s.wgPort} allowed-address=10.255.0.1/32 persistent-keepalive=25s comment="SpiritNet RADIUS"`,
    `/ip address remove [find comment="SpiritNet tunnel"]`,
    `/ip address add address=${r.tunnelIp}/16 interface="spiritnet-wg" comment="SpiritNet tunnel"`,
    ``,
    `# --- RADIUS (auth + accounting) and CoA/Disconnect from the server ---`,
    `/radius remove [find comment="SpiritNet"]`,
    `/radius add service=hotspot,ppp address=10.255.0.1 secret=${q(r.radiusSecret)} src-address=${r.tunnelIp} timeout=3s comment="SpiritNet"`,
    `/radius incoming set accept=yes port=3799`,
    `/ip firewall filter remove [find comment="SpiritNet CoA"]`,
    `:if ([:len [/ip firewall filter find]] > 0) do={ /ip firewall filter add chain=input protocol=udp dst-port=3799 in-interface="spiritnet-wg" action=accept comment="SpiritNet CoA" place-before=0 } else={ /ip firewall filter add chain=input protocol=udp dst-port=3799 in-interface="spiritnet-wg" action=accept comment="SpiritNet CoA" }`,
    `/ip firewall nat remove [find comment="SpiritNet"]`,
  );

  if (r.enablePppoe) {
    add(
      ``,
      `# --- PPPoE server (${pp.network}/${pp.prefix}) ---`,
      `/ip firewall nat add chain=srcnat src-address=${pp.network}/${pp.prefix} action=masquerade comment="SpiritNet"`,
      `/interface pppoe-server server remove [find service-name="spiritnet"]`,
      `/ppp profile remove [find name="spiritnet"]`,
      `/ip pool remove [find name="spiritnet-pppoe"]`,
      `/ip pool add name="spiritnet-pppoe" ranges=${pp.first}-${pp.last}`,
      `/ppp profile add name="spiritnet" local-address=${pp.gw} remote-address="spiritnet-pppoe" dns-server=${pp.gw} only-one=yes change-tcp-mss=yes use-encryption=no`,
      `/interface pppoe-server server add service-name="spiritnet" interface=${q(r.pppoeInterface)} default-profile="spiritnet" authentication=pap,chap,mschap2 one-session-per-host=yes keepalive-timeout=30 disabled=no`,
      `/ppp aaa set use-radius=yes accounting=yes interim-update=5m`,
    );
  }

  if (r.enableHotspot) {
    add(
      ``,
      `# --- Hotspot (${hs.network}/${hs.prefix}) ---`,
      `/ip firewall nat add chain=srcnat src-address=${hs.network}/${hs.prefix} action=masquerade comment="SpiritNet"`,
      `/ip hotspot remove [find name="spiritnet"]`,
      `/ip hotspot profile remove [find name="spiritnet"]`,
      `/ip dhcp-server remove [find name="spiritnet-hs"]`,
      `/ip dhcp-server network remove [find comment="SpiritNet hotspot"]`,
      `/ip pool remove [find name="spiritnet-hs"]`,
      `/ip address remove [find comment="SpiritNet hotspot"]`,
      `/ip address add address=${hs.gw}/${hs.prefix} interface=${q(r.hotspotInterface)} comment="SpiritNet hotspot"`,
      `/ip pool add name="spiritnet-hs" ranges=${hs.first}-${hs.last}`,
      `/ip dhcp-server add name="spiritnet-hs" interface=${q(r.hotspotInterface)} address-pool="spiritnet-hs" lease-time=1h disabled=no`,
      `/ip dhcp-server network add address=${hs.network}/${hs.prefix} gateway=${hs.gw} dns-server=${hs.gw} comment="SpiritNet hotspot"`,
      ``,
      `# captive portal pages (stored in flash/ on devices that have it)`,
      `{`,
      `  :local base ""`,
      `  :if ([:len [/file find name="flash"]] > 0) do={ :set base "flash/" }`,
       '  :if ([:len [/file find name=($base . "spiritnet-portal")]] = 0) do={ /file add name=($base . "spiritnet-portal") type=directory }',
      `  :foreach f in={"login.html";"alogin.html";"status.html";"logout.html";"error.html";"redirect.html";"rlogin.html"} do={`,
      `    /tool fetch url=(${q(s.portalUrl)} . "&file=" . $f) dst-path=($base . "spiritnet-portal/" . $f)`,
      `  }`,
      `  /ip hotspot profile add name="spiritnet" hotspot-address=${hs.gw} dns-name="${r.tenantSlug}.wifi" html-directory=($base . "spiritnet-portal") login-by=http-pap,cookie,mac-cookie http-cookie-lifetime=1d use-radius=yes radius-accounting=yes radius-interim-update=5m nas-port-type=wireless-802.11`,
      `}`,
      `/ip hotspot add name="spiritnet" interface=${q(r.hotspotInterface)} address-pool="spiritnet-hs" profile="spiritnet" addresses-per-mac=2 disabled=no`,
      `/ip hotspot walled-garden remove [find comment="SpiritNet"]`,
      `/ip hotspot walled-garden ip remove [find comment="SpiritNet"]`,
      ...s.walledGarden.flatMap((h) => [
        `/ip hotspot walled-garden add dst-host=${q(h)} comment="SpiritNet"`,
        // an IP address must go in dst-address: RouterOS marks the rule invalid if it is in dst-host
        `/ip hotspot walled-garden ip add ${/^(\d{1,3}\.){3}\d{1,3}$/.test(h) ? `dst-address=${h}` : `dst-host=${q(h)}`} action=accept comment="SpiritNet"`,
      ]),
    );
  }

  add(
    ``,
    `/file remove [find name="spiritnet.rsc"]`,
    `:log info "SpiritNet: install finished"`,
    `:put "SpiritNet install finished. Tunnel ${r.tunnelIp} -> RADIUS 10.255.0.1. Check /interface wireguard peers for a recent handshake."`,
  );
  return L.join("\n") + "\n";
}
