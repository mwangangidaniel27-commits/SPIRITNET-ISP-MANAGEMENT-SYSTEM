import { buildInstallScript, netInfo } from "./rsc.ts";
import { portalFiles } from "./portal.ts";

function assert(c: unknown, m: string) { if (!c) throw new Error(m); }

Deno.test("netInfo", () => {
  const n = netInfo("10.10.0.0/22");
  assert(n.gw === "10.10.0.1" && n.first === "10.10.0.10" && n.last === "10.10.3.254", JSON.stringify(n));
});

Deno.test("X25519 key generation works in the edge runtime", async () => {
  const kp = await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"]) as CryptoKeyPair;
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  assert(raw.length === 32, "pub len");
});

Deno.test("portal JS never contains MikroTik's $( marker except intended vars", () => {
  const html = portalFiles({ api: "https://x.supabase.co/functions/v1/portal-api", tenant: "demo", ispName: "Demo", color: "#0E7C66", support: "0700" })["login.html"];
  const script = html.slice(html.indexOf("<script>"));
  const markers = script.match(/\$\([a-z-]+\)/g) ?? [];
  assert(markers.every((m) => m === "$(mac)"), markers.join(","));
});

Deno.test("install script", async () => {
  const s = buildInstallScript({
    name: "Kasarani POP", identity: "snr-demo-01", tenantName: "Demo Net", tenantSlug: "demo-net",
    tunnelIp: "10.255.0.2", wgPrivateKey: "<ROUTER_WG_PRIVATE_KEY>", radiusSecret: "<RADIUS_SECRET>",
    hotspotInterface: "bridge-hotspot", pppoeInterface: "bridge-pppoe",
    hotspotNetwork: "10.10.0.0/22", pppoeNetwork: "10.20.0.0/22", enableHotspot: true, enablePppoe: true,
  }, {
    wgEndpoint: "radius.example.com", wgPort: 51820, wgPublicKey: "<SERVER_WG_PUBLIC_KEY>",
    portalUrl: "https://<project>.supabase.co/functions/v1/router-script?token=<INSTALL_TOKEN>",
    walledGarden: ["<project>.supabase.co"],
  });
  assert(s.includes("/radius add service=hotspot,ppp"), "radius");
  assert(s.includes("pppoe-server server add"), "pppoe");
  await Deno.writeTextFile(new URL("../../../mikrotik/spiritnet-install.example.rsc", import.meta.url), s);
});
