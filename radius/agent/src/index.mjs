// SpiritNet radius-agent: runs next to FreeRADIUS on the RADIUS node.
//  1. Sends Disconnect-Requests queued in coa_queue (expired/suspended users) to routers over WireGuard
//  2. Keeps WireGuard peers in sync with the routers table (new router => new peer, deleted => removed)
//     and reports each router's latest WireGuard handshake as its heartbeat (router online status)
//  3. Sends queued SMS via each ISP's Africa's Talking account
// Least privilege: the DB role can only call radius.agent_* functions (no table access). Jobs are
// claimed with a lease (FOR UPDATE SKIP LOCKED), so several agents or overlapping ticks never
// double-send. No Docker socket: FreeRADIUS discovers new routers itself (dynamic clients).
import pg from "pg";
import os from "node:os";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { disconnect } from "./radius.mjs";

const run = promisify(execFile);
const WORKER = `${os.hostname()}:${process.pid}`;
const WG_IF = process.env.WG_INTERFACE ?? "wg0";
const INTERVAL = Number(process.env.POLL_MS ?? 5000);
const WG_KEY = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$/;
const TUNNEL_IP = /^10\.255\.(\d{1,3})\.(\d{1,3})$/;
const log = (...a) => console.log(new Date().toISOString(), ...a);

export function validPeer(key, ip) {
  const m = TUNNEL_IP.exec(ip ?? "");
  if (!WG_KEY.test(key ?? "") || !m) return false;
  const [a, b] = [Number(m[1]), Number(m[2])];
  if (a > 255 || b > 255) return false;
  return !(a === 0 && b <= 1) && !(a === 255 && b === 255); // .0.0 network, .0.1 server, broadcast
}

/** `wg show <if> latest-handshakes` -> Map(publicKey -> unix seconds); 0 = never. Invalid lines are dropped. */
export function parseHandshakes(stdout) {
  const out = new Map();
  for (const line of String(stdout).split("\n")) {
    const [key, ts] = line.trim().split(/\s+/);
    if (WG_KEY.test(key ?? "") && /^\d{1,12}$/.test(ts ?? "")) out.set(key, Number(ts));
  }
  return out;
}

/** Only report handshakes that are new since the last report (keeps DB writes minimal). */
export function heartbeatsToSend(handshakes, lastSent, known) {
  const list = [];
  for (const [key, ts] of handshakes) {
    if (ts > 0 && known.has(key) && lastSent.get(key) !== ts) list.push({ public_key: key, handshake: ts });
  }
  return list;
}

export function toE164(p) {
  const d = String(p).replace(/\D/g, "");
  if (/^254[17]\d{8}$/.test(d)) return "+" + d;
  if (/^0[17]\d{8}$/.test(d)) return "+254" + d.slice(1);
  return null;
}

let pool;
function db() {
  pool ??= new pg.Pool({
    connectionString: process.env.DATABASE_URL, max: 3,
    ssl: process.env.DB_SSL === "false" ? false : { rejectUnauthorized: false },
  });
  return pool;
}

async function processCoa() {
  const { rows } = await db().query("select * from radius.agent_claim_coa($1, 50)", [WORKER]);
  await Promise.all(rows.map(async (j) => {
    try {
      const res = await disconnect({ host: j.host, secret: j.secret, username: j.username });
      await db().query("select radius.agent_finish_coa($1, true, $2)", [j.job_id, res === "nak" ? "NAK (user probably already offline)" : null]);
      log("coa", j.username, j.host, res);
    } catch (e) {
      await db().query("select radius.agent_finish_coa($1, false, $2)", [j.job_id, String(e.message)]);
      log("coa error", j.username, e.message);
    }
  }));
}

async function syncWireguard() {
  if (process.env.WG_SYNC === "false") return;
  const { rows } = await db().query("select * from radius.agent_wireguard_peers()");
  const want = new Map();
  for (const r of rows) {
    if (validPeer(r.public_key, r.tunnel_ip)) want.set(r.public_key, r.tunnel_ip);
    else log("skipping invalid peer", String(r.tunnel_ip));
  }
  const { stdout } = await run("wg", ["show", WG_IF, "allowed-ips"]);
  const have = new Map(stdout.trim().split("\n").filter(Boolean).map((l) => {
    const [key, ips] = l.split("\t");
    return [key, (ips ?? "").split("/")[0]];
  }));
  for (const [key, ip] of want) {
    if (have.get(key) !== ip) {
      // execFile (no shell) + validated key/ip: no argument injection possible
      await run("wg", ["set", WG_IF, "peer", key, "allowed-ips", `${ip}/32`]);
      log("wg peer added", ip);
    }
  }
  for (const key of have.keys()) {
    if (!want.has(key) && WG_KEY.test(key)) {
      await run("wg", ["set", WG_IF, "peer", key, "remove"]);
      log("wg peer removed", key.slice(0, 8));
    }
  }

  // heartbeat: a router is "online" while its tunnel keeps handshaking (about every 2 minutes)
  const { stdout: hs } = await run("wg", ["show", WG_IF, "latest-handshakes"]);
  const beats = heartbeatsToSend(parseHandshakes(hs), lastHeartbeat, want);
  if (beats.length) {
    await db().query("select radius.agent_router_heartbeat($1::jsonb)", [JSON.stringify(beats)]);
    for (const b of beats) lastHeartbeat.set(b.public_key, b.handshake);
  }
}
const lastHeartbeat = new Map();

async function sendSms() {
  const { rows } = await db().query("select * from radius.agent_claim_sms($1, 50)", [WORKER]);
  for (const m of rows) {
    const to = toE164(m.phone);
    if (!m.at_username || !m.at_api_key || !to) {
      await db().query("select radius.agent_finish_sms($1, false, $2, true)", [m.job_id, to ? "SMS not configured for this ISP" : "invalid phone"]);
      continue;
    }
    try {
      const host = m.at_username === "sandbox" ? "api.sandbox.africastalking.com" : "api.africastalking.com";
      const body = new URLSearchParams({ username: m.at_username, to, message: m.message });
      if (m.at_sender_id) body.set("from", m.at_sender_id);
      const res = await fetch(`https://${host}/version1/messaging`, {
        method: "POST",
        headers: { apiKey: m.at_api_key, Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
        body,
        signal: AbortSignal.timeout(10000),
      });
      const out = await res.json().catch(() => ({}));
      const status = out?.SMSMessageData?.Recipients?.[0]?.status;
      if (!res.ok || status !== "Success") throw new Error(status ?? `HTTP ${res.status}`);
      await db().query("select radius.agent_finish_sms($1, true, null, false)", [m.job_id]);
    } catch (e) {
      await db().query("select radius.agent_finish_sms($1, false, $2, false)", [m.job_id, String(e.message)]);
    }
  }
}

// one tick at a time per process (a slow tick never overlaps the next)
let running = false;
async function tick() {
  if (running) return;
  running = true;
  try {
    for (const [name, fn] of [["coa", processCoa], ["wireguard", syncWireguard], ["sms", sendSms]]) {
      try { await fn(); } catch (e) { log(`${name} error:`, e.message); }
    }
  } finally {
    running = false;
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  log(`radius-agent ${WORKER} started (every ${INTERVAL}ms)`);
  await tick();
  setInterval(tick, INTERVAL);
}
