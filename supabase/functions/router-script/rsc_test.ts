import { buildInstallScript, netInfo, q, RouterInfo, ServerInfo } from "./rsc.ts";
import { h, js, portalFiles } from "./portal.ts";

function assert(c: unknown, m: string) {
  if (!c) throw new Error(m);
}
function throws(fn: () => unknown, m: string) {
  try {
    fn();
  } catch {
    return;
  }
  throw new Error(`expected throw: ${m}`);
}

const KEY_A = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=";
const KEY_B = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=";
const router: RouterInfo = {
  name: "Kasarani POP", identity: "snr-demo-01", tenantName: "Demo Net", tenantSlug: "demo-net",
  tunnelIp: "10.255.0.2", wgPrivateKey: KEY_A, radiusSecret: "abcdef0123456789abcdef01",
  hotspotInterface: "bridge-hotspot", pppoeInterface: "bridge-pppoe",
  hotspotNetwork: "10.10.0.0/22", pppoeNetwork: "10.20.0.0/22", enableHotspot: true, enablePppoe: true,
};
const server: ServerInfo = {
  wgEndpoint: "radius.example.com", wgPort: 51820, wgPublicKey: KEY_B,
  portalUrl: "https://project.supabase.co/functions/v1/router-script?token=0123456789abcdef0123456789abcdef0123",
  walledGarden: ["project.supabase.co"],
};

Deno.test("netInfo", () => {
  const n = netInfo("10.10.0.0/22");
  assert(n.gw === "10.10.0.1" && n.first === "10.10.0.10" && n.last === "10.10.3.254", JSON.stringify(n));
});

Deno.test("X25519 key generation works in the edge runtime", async () => {
  const kp = await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"]) as CryptoKeyPair;
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  assert(raw.length === 32, "pub len");
});

Deno.test("RouterOS quoting neutralises variable/command substitution and line breaks", () => {
  assert(q('a"b') === '"a\\"b"', "quote");
  assert(q("x$[/system reset]") === '"x\\$[/system reset]"', "dollar");
  assert(!q("a\nb").includes("\n"), "newline");
});

Deno.test("generator refuses unsafe inputs (defence in depth)", () => {
  throws(() => buildInstallScript({ ...router, hotspotInterface: 'eth"1' }, server), "interface");
  throws(() => buildInstallScript({ ...router, tunnelIp: "8.8.8.8" }, server), "tunnel");
  throws(() => buildInstallScript({ ...router, wgPrivateKey: "x" }, server), "key");
  throws(() => buildInstallScript(router, { ...server, wgEndpoint: "a b;/system reset" }), "endpoint");
  const s = buildInstallScript({ ...router, name: "Evil\n/system reset" }, server);
  assert(!s.includes("\n/system reset"), "name cannot inject a command line");
});

Deno.test("portal escapes tenant text and never leaks $( markers", () => {
  const html = portalFiles({ api: "https://x.supabase.co/functions/v1/portal-api", tenant: "demo", ispName: "<img src=x onerror=alert(1)> $(link-logout)", color: "red;}</style>", support: "0700" })["login.html"];
  assert(!html.includes("<img src=x"), "html escaped");
  assert(!html.includes("$(link-logout)"), "no mikrotik var injection");
  assert(!html.includes("red;}"), "colour validated");
  const script = html.slice(html.indexOf("<script>"));
  const markers = script.match(/\$\([a-z-]+\)/g) ?? [];
  assert(markers.every((m) => m === "$(mac)"), markers.join(","));
  assert(script.includes("token:CLAIM"), "status poll sends claim token");
  assert(h("$(x)") === "&#36;(x)" && !js("</script>").includes("</"), "helpers");
});

Deno.test("install script (writes the example with placeholders)", async () => {
  const s = buildInstallScript(router, server);
  assert(s.includes("/radius add service=hotspot,ppp"), "radius");
  assert(s.includes("pppoe-server server add"), "pppoe");
  const example = s.replaceAll(KEY_A, "<ROUTER_WG_PRIVATE_KEY>").replaceAll(KEY_B, "<SERVER_WG_PUBLIC_KEY>")
    .replaceAll(router.radiusSecret, "<RADIUS_SECRET>").replaceAll("0123456789abcdef0123456789abcdef0123", "<INSTALL_TOKEN>")
    .replaceAll("project.supabase.co", "<project>.supabase.co").replace(/# Generated .*/, "# Generated <timestamp>");
  await Deno.writeTextFile(new URL("../../../mikrotik/spiritnet-install.example.rsc", import.meta.url), example);
});

Deno.test("walled garden: a server given as an IP address is allowed by address, a domain by name", () => {
  const byIp = buildInstallScript(router, { ...server, walledGarden: ["10.77.0.4"] });
  assert(byIp.includes('walled-garden ip add dst-address=10.77.0.4 action=accept'), "IP uses dst-address");
  assert(!byIp.includes('walled-garden ip add dst-host'), "RouterOS marks an IP in dst-host invalid");
  const byName = buildInstallScript(router, server);
  assert(byName.includes('walled-garden ip add dst-host="project.supabase.co" action=accept'), "domain uses dst-host");
});
