// Live integration test: a real FreeRADIUS (configured from ../freeradius) against a scratch
// Postgres with all migrations applied, with "routers" simulated by binding to WireGuard-range
// source addresses on loopback. See docs/TESTING.md for setup.
//
//   node radius/agent/test/live_radius.mjs <db-url-as-postgres-superuser>
import dgram from "node:dgram";
import crypto from "node:crypto";
import assert from "node:assert/strict";
import pg from "pg";

const SERVER = process.env.RADIUS_HOST ?? "10.255.0.1";
const AUTH = Number(process.env.AUTH_PORT ?? 1812), ACCT = Number(process.env.ACCT_PORT ?? 1813);
const db = new pg.Client({ connectionString: process.argv[2] });
const A = { ip: "10.255.0.2", secret: "routerAsecret0000000001" };
const B = { ip: "10.255.0.3", secret: "routerBsecret0000000001" };
const NEW = { ip: "10.255.0.4", secret: "routerNsecret0000000001" };
const NOBODY = { ip: "10.255.0.5", secret: "whatever00000000000001" };

const attr = (t, v) => { const b = Buffer.isBuffer(v) ? v : Buffer.from(String(v)); return Buffer.concat([Buffer.from([t, b.length + 2]), b]); };
const int = (t, n) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return attr(t, b); };
const ip4 = (t, s) => attr(t, Buffer.from(s.split(".").map(Number)));

function papEncrypt(pw, secret, ra) {
  const p = Buffer.alloc(Math.ceil(Math.max(pw.length, 1) / 16) * 16); Buffer.from(pw).copy(p);
  const out = []; let prev = ra;
  for (let i = 0; i < p.length; i += 16) {
    const h = crypto.createHash("md5").update(Buffer.concat([Buffer.from(secret), prev])).digest();
    const c = Buffer.alloc(16); for (let j = 0; j < 16; j++) c[j] = p[i + j] ^ h[j];
    out.push(c); prev = c;
  }
  return Buffer.concat(out);
}

function send(router, port, code, attrs) {
  return new Promise((resolve) => {
    const sock = dgram.createSocket("udp4");
    const id = crypto.randomInt(256);
    const finish = (v) => { clearTimeout(t); sock.close(); resolve(v); };
    const t = setTimeout(() => finish(null), 1500);
    sock.bind({ address: router.ip, port: 0 }, () => {
      let ra = code === 1 ? crypto.randomBytes(16) : Buffer.alloc(16);
      let body = Buffer.concat(attrs(ra));
      if (code === 1) body = Buffer.concat([body, attr(80, Buffer.alloc(16))]); // Message-Authenticator placeholder
      const hdr = Buffer.alloc(4); hdr[0] = code; hdr[1] = id; hdr.writeUInt16BE(20 + body.length, 2);
      let pkt = Buffer.concat([hdr, ra, body]);
      if (code === 1) {
        const ma = crypto.createHmac("md5", router.secret).update(pkt).digest();
        ma.copy(pkt, pkt.length - 16);
      } else {
        ra = crypto.createHash("md5").update(Buffer.concat([hdr, Buffer.alloc(16), body, Buffer.from(router.secret)])).digest();
        pkt = Buffer.concat([hdr, ra, body]);
      }
      sock.on("message", (m) => {
        const attrsOut = {}; let i = 20;
        while (i < m.length) {
          const t2 = m[i], l = m[i + 1], v = m.subarray(i + 2, i + l);
          if (t2 === 26 && v.readUInt32BE(0) === 14988) attrsOut[`mikrotik-${v[4]}`] = v.subarray(6, 4 + v[5]).toString();
          else if (t2 === 27) attrsOut["Session-Timeout"] = v.readUInt32BE(0);
          i += l;
        }
        finish({ code: m[0], attrs: attrsOut });
      });
      sock.send(pkt, port, SERVER);
    });
  });
}
const auth = (r, user, pw) => send(r, AUTH, 1, (ra) => [attr(1, user), attr(2, papEncrypt(pw, r.secret, ra)), ip4(4, r.ip)]);
const acct = (r, user, type, sid, extra = [], nasIp = r.ip) =>
  send(r, ACCT, 4, () => [attr(1, user), int(40, type), attr(44, sid), ip4(4, nasIp), ...extra]);

const ACCEPT = 2, REJECT = 3, ACCT_RESP = 5;
let passed = 0;
const ok = (m) => { passed++; console.log("PASS", m); };

await db.connect();
const q = (s, p) => db.query(s, p);

// fixtures (superuser)
await q(`delete from radius.radacct; delete from radius.radpostauth; delete from tenants where slug in ('live-a','live-b')`);
const tA = (await q(`insert into tenants(name,slug) values ('Live A','live-a') returning id`)).rows[0].id;
const tB = (await q(`insert into tenants(name,slug) values ('Live B','live-b') returning id`)).rows[0].id;
await q(`insert into routers(tenant_id,name,identity,tunnel_ip,radius_secret) values ($1,'A','snr-live-a','10.255.0.2',$2),($3,'B','snr-live-b','10.255.0.3',$4)`, [tA, A.secret, tB, B.secret]);
const plan = (await q(`insert into plans(tenant_id,name,service,price,duration_minutes,upload_kbps,download_kbps,data_cap_mb) values ($1,'P','pppoe',100,60,1024,4096,500) returning id`, [tA])).rows[0].id;
await q(`insert into service_accounts(tenant_id,service,username,password,plan_id,status,expires_at,period_started_at,data_allowance_bytes)
         values ($1,'pppoe','jane','pw1secret',$2,'active',now()+interval '1 hour',now(),524288000),
                ($1,'pppoe','oldbob','pw2secret',$2,'active',now()-interval '1 minute',now()-interval '61 minutes',null)`, [tA, plan]);

let r = await auth(A, "jane", "pw1secret");
assert.equal(r?.code, ACCEPT, "jane accepted on own router");
assert.equal(r.attrs["mikrotik-8"], "1024k/4096k");
assert.ok(r.attrs["Session-Timeout"] <= 3600 && r.attrs["Session-Timeout"] > 3500);
ok("valid user accepted with rate limit + exact session timeout (dynamic client resolved from DB)");

r = await auth(B, "jane", "pw1secret");
assert.equal(r?.code, REJECT); ok("same username rejected on another ISP's router (tenant isolation)");
r = await auth(A, "jane", "wrong");
assert.equal(r?.code, REJECT); ok("wrong password rejected");
r = await auth(A, "oldbob", "pw2secret");
assert.equal(r?.code, REJECT); ok("expired account rejected");
r = await auth(NOBODY, "jane", "pw1secret");
assert.equal(r, null); ok("unknown tunnel address gets no answer");
r = await auth({ ...A, secret: "not-the-secret-000000" }, "jane", "pw1secret");
assert.notEqual(r?.code, ACCEPT); ok("wrong RADIUS secret never accepted");

// accounting + spoofing
r = await acct(A, "jane", 1, "sess-1", [ip4(8, "10.20.0.50")]);
assert.equal(r?.code, ACCT_RESP);
let row = (await q(`select host(nasipaddress) nas, tenant_id from radius.radacct where acctsessionid='sess-1'`)).rows;
assert.equal(row.length, 1); assert.equal(row[0].nas, "10.255.0.2"); assert.equal(row[0].tenant_id, tA);
ok("accounting start recorded against the sending router + tenant");

r = await acct(B, "jane", 3, "sess-1", [int(42, 999999), int(43, 999999)], "10.255.0.2"); // B claims to be A
const spoof = (await q(`select host(nasipaddress) nas, tenant_id, acctinputoctets from radius.radacct where acctsessionid='sess-1' order by radacctid`)).rows;
assert.equal(spoof[0].acctinputoctets, "0", "A's session untouched by B");
assert.ok(spoof.every((x) => x.nas === "10.255.0.2" ? x.tenant_id === tA : x.tenant_id === tB));
ok("router B spoofing NAS-IP-Address cannot modify router A's session");

r = await auth(A, "jane", "pw1secret");
assert.equal(r?.code, REJECT); ok("Simultaneous-Use enforced while a session is open");

await acct(A, "jane", 3, "sess-1", [int(42, 1000), int(43, 1048576)]);
const lim = Number((await q(`select value from radius.radreply where username='jane' and attribute='Mikrotik-Total-Limit'`)).rows[0].value);
assert.equal(lim, 524288000 - 1049576); ok("interim usage reduces remaining data allowance");
await acct(A, "jane", 2, "sess-1", [int(42, 1000), int(43, 1048576), int(46, 120)]);

// router added while FreeRADIUS is running
await q(`insert into routers(tenant_id,name,identity,tunnel_ip,radius_secret) values ($1,'New','snr-live-n','10.255.0.4',$2)`, [tA, NEW.secret]);
r = await auth(NEW, "jane", "pw1secret");
assert.equal(r?.code, ACCEPT); ok("router added at runtime works immediately (no restart, no docker socket)");

console.log(`ALL ${passed} LIVE RADIUS TESTS PASSED`);
await q(`delete from radius.radacct; delete from radius.radpostauth; delete from tenants where slug in ('live-a','live-b')`);
await db.end();
