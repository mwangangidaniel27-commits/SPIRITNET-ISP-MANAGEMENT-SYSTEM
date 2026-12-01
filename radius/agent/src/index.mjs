// SpiritNet radius-agent: runs next to FreeRADIUS on the RADIUS server.
//  1. Sends Disconnect-Requests queued in public.coa_queue (expired/suspended users) to routers over WireGuard
//  2. Keeps WireGuard peers in sync with public.routers (new router => new peer, deleted => removed)
//  3. Sends queued SMS (public.sms_outbox) via each ISP's Africa's Talking account
import pg from "pg";
import { execFile } from "node:child_process";
import http from "node:http";
import { promisify } from "node:util";
import { disconnect } from "./radius.mjs";

const run = promisify(execFile);
const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL, max: 4, ssl: process.env.DB_SSL === "false" ? false : { rejectUnauthorized: false } });
const WG_IF = process.env.WG_INTERFACE ?? "wg0";
const INTERVAL = Number(process.env.POLL_MS ?? 5000);
const log = (...a) => console.log(new Date().toISOString(), ...a);

async function processCoa() {
  const client = await pool.connect();
  try {
    await client.query("begin");
    const { rows } = await client.query(`
      select q.id, q.username, q.attempts, host(r.tunnel_ip) as host, r.radius_secret as secret
      from public.coa_queue q join public.routers r on r.id = q.router_id
      where q.status = 'pending' order by q.created_at limit 50 for update of q skip locked`);
    for (const j of rows) {
      try {
        const res = await disconnect({ host: j.host, secret: j.secret, username: j.username });
        await client.query(`update public.coa_queue set status='done', processed_at=now(), attempts=attempts+1, last_error=$2 where id=$1`,
          [j.id, res === "nak" ? "NAK (user probably already offline)" : null]);
        log("coa", j.username, j.host, res);
      } catch (e) {
        const failed = j.attempts + 1 >= 5;
        await client.query(`update public.coa_queue set status=$2, attempts=attempts+1, last_error=$3 where id=$1`,
          [j.id, failed ? "failed" : "pending", String(e.message)]);
        log("coa error", j.username, e.message);
      }
    }
    await client.query("commit");
  } catch (e) {
    await client.query("rollback").catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

// FreeRADIUS loads SQL clients (radius.nas) only at startup, so restart it when routers change.
// Uses the Docker Engine API over the mounted socket.
const RADIUS_CONTAINER = process.env.FREERADIUS_CONTAINER ?? "spiritnet-freeradius";
function restartFreeradius() {
  if (process.env.RESTART_FREERADIUS === "false") return Promise.resolve();
  return new Promise((resolve, reject) => {
    const req = http.request(
      { socketPath: "/var/run/docker.sock", path: `/containers/${RADIUS_CONTAINER}/restart?t=2`, method: "POST" },
      (res) => { res.resume(); res.statusCode < 300 ? resolve() : reject(new Error(`docker restart HTTP ${res.statusCode}`)); },
    );
    req.on("error", reject);
    req.end();
  });
}

async function syncWireguard() {
  if (process.env.WG_SYNC === "false") return;
  const { rows } = await pool.query(`select wg_public_key as key, host(tunnel_ip) as ip from public.routers
                                     where wg_public_key is not null and tunnel_ip is not null`);
  const want = new Map(rows.map((r) => [r.key, r.ip]));
  const { stdout } = await run("wg", ["show", WG_IF, "allowed-ips"]);
  const have = new Map(stdout.trim().split("\n").filter(Boolean).map((l) => {
    const [key, ips] = l.split("\t");
    return [key, (ips ?? "").split("/")[0]];
  }));
  let changed = false;
  for (const [key, ip] of want) {
    if (have.get(key) !== ip) {
      await run("wg", ["set", WG_IF, "peer", key, "allowed-ips", `${ip}/32`]);
      log("wg peer added", ip);
      changed = true;
    }
  }
  for (const key of have.keys()) {
    if (!want.has(key)) {
      await run("wg", ["set", WG_IF, "peer", key, "remove"]);
      log("wg peer removed", key.slice(0, 8));
      changed = true;
    }
  }
  if (changed) {
    await restartFreeradius();
    log("freeradius restarted to load router list");
  }
}

export function toE164(p) {
  const d = String(p).replace(/\D/g, "");
  if (/^0[17]\d{8}$/.test(d)) return "+254" + d.slice(1);
  if (/^[17]\d{8}$/.test(d)) return "+254" + d;
  return "+" + d;
}

async function sendSms() {
  const { rows } = await pool.query(`
    select s.id, s.phone, s.message, s.attempts, c.at_username, c.at_api_key, c.at_sender_id
    from public.sms_outbox s left join public.tenant_payment_configs c on c.tenant_id = s.tenant_id
    where s.status = 'pending' order by s.created_at limit 50`);
  for (const m of rows) {
    if (!m.at_username || !m.at_api_key) {
      await pool.query(`update public.sms_outbox set status='failed', last_error='SMS not configured for this ISP' where id=$1`, [m.id]);
      continue;
    }
    try {
      const host = m.at_username === "sandbox" ? "api.sandbox.africastalking.com" : "api.africastalking.com";
      const body = new URLSearchParams({ username: m.at_username, to: toE164(m.phone), message: m.message });
      if (m.at_sender_id) body.set("from", m.at_sender_id);
      const res = await fetch(`https://${host}/version1/messaging`, {
        method: "POST",
        headers: { apiKey: m.at_api_key, Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
        body,
      });
      const out = await res.json().catch(() => ({}));
      const status = out?.SMSMessageData?.Recipients?.[0]?.status;
      if (!res.ok || (status && status !== "Success")) throw new Error(status ?? `HTTP ${res.status}`);
      await pool.query(`update public.sms_outbox set status='done', sent_at=now(), attempts=attempts+1 where id=$1`, [m.id]);
    } catch (e) {
      await pool.query(`update public.sms_outbox set status=$2, attempts=attempts+1, last_error=$3 where id=$1`,
        [m.id, m.attempts + 1 >= 3 ? "failed" : "pending", String(e.message)]);
    }
  }
}

async function tick() {
  for (const [name, fn] of [["coa", processCoa], ["wireguard", syncWireguard], ["sms", sendSms]]) {
    try { await fn(); } catch (e) { log(`${name} error:`, e.message); }
  }
}

log(`radius-agent started (every ${INTERVAL}ms)`);
await tick();
setInterval(tick, INTERVAL);
