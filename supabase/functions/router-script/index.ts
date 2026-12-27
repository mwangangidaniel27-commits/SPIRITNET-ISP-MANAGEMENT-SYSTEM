// Serves the MikroTik install script and captive-portal files for one router.
//   GET /router-script?token=<install_token>                 -> spiritnet.rsc
//   GET /router-script?token=<install_token>&file=login.html -> portal page
// On first call the router gets a WireGuard key pair and a tunnel IP; the radius-agent
// picks up the public key and adds the peer on the server.
import { adminClient, env, functionsBase, text } from "../_shared/util.ts";
import { buildInstallScript } from "./rsc.ts";
import { portalFiles } from "./portal.ts";

const db = adminClient();

function b64(buf: ArrayBuffer | Uint8Array) {
  const u = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  return btoa(String.fromCharCode(...u));
}

export async function wireguardKeyPair() {
  const kp = (await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"])) as CryptoKeyPair;
  const pub = await crypto.subtle.exportKey("raw", kp.publicKey);
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", kp.privateKey));
  return { privateKey: b64(pkcs8.slice(pkcs8.length - 32)), publicKey: b64(pub) };
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const token = url.searchParams.get("token") ?? "";
  const file = url.searchParams.get("file");
  if (!/^[a-f0-9]{36}$/.test(token)) return text("# invalid token", "text/plain", 400);

  const { data: r } = await db.from("routers").select("*, tenants(name,slug,support_phone,brand_color,is_active)")
    .eq("install_token", token).maybeSingle();
  // same answer for unknown and expired tokens; tokens are re-issued (24h) each time an admin opens the command
  if (!r || !r.install_token_expires_at || Date.parse(r.install_token_expires_at) < Date.now() || !r.tenants?.is_active) {
    return text("# install link expired - open the router in the SpiritNet app to get a new command", "text/plain", 404);
  }
  // deno-lint-ignore no-explicit-any
  const t = (r as any).tenants;
  const FILES = ["login.html", "alogin.html", "status.html", "logout.html", "error.html", "redirect.html", "rlogin.html"];
  if (file && !FILES.includes(file)) return text("not found", "text/plain", 404);

  if (file) {
    const files = portalFiles({
      api: `${functionsBase()}/portal-api`,
      tenant: t.slug,
      ispName: t.name,
      color: t.brand_color ?? "#0E7C66",
      support: t.support_phone ?? "",
    });
    const body = files[file];
    if (!body) return text("not found", "text/plain", 404);
    return text(body, "text/html; charset=utf-8");
  }

  // first install: keys + tunnel address
  if (!r.wg_private_key) {
    const k = await wireguardKeyPair();
    await db.from("routers").update({ wg_private_key: k.privateKey, wg_public_key: k.publicKey }).eq("id", r.id);
    r.wg_private_key = k.privateKey;
  }
  const { data: tunnelIp } = await db.rpc("assign_router_tunnel", { p_router: r.id });

  const supabaseHost = new URL(functionsBase()).hostname; // what routers and portal users actually reach
  const { data: cfg } = await db.from("tenant_payment_configs").select("intasend_publishable_key,intasend_env")
    .eq("tenant_id", r.tenant_id).maybeSingle();
  const walled = [supabaseHost];
  if (cfg?.intasend_publishable_key) {
    walled.push(cfg.intasend_env === "live" ? "payment.intasend.com" : "sandbox.intasend.com", "*.intasend.com");
  }

  const script = buildInstallScript(
    {
      name: r.name,
      identity: r.identity,
      tenantName: t.name,
      tenantSlug: t.slug,
      tunnelIp: String(tunnelIp),
      wgPrivateKey: r.wg_private_key,
      radiusSecret: r.radius_secret,
      hotspotInterface: r.hotspot_interface,
      pppoeInterface: r.pppoe_interface,
      hotspotNetwork: r.hotspot_network,
      pppoeNetwork: r.pppoe_network,
      enableHotspot: r.enable_hotspot,
      enablePppoe: r.enable_pppoe,
    },
    {
      wgEndpoint: env("RADIUS_PUBLIC_HOST"),
      wgPort: Number(env("WG_SERVER_PORT", "51820")),
      wgPublicKey: env("WG_SERVER_PUBLIC_KEY"),
      portalUrl: `${functionsBase()}/router-script?token=${token}`,
      walledGarden: walled,
    },
  );
  return text(script);
});
