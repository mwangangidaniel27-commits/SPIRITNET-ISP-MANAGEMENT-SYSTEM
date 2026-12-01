import { test } from "node:test";
import assert from "node:assert/strict";
import dgram from "node:dgram";
import crypto from "node:crypto";
import { buildPacket, CODES, disconnect, validateResponse } from "../src/radius.mjs";
import { toE164, validPeer } from "../src/index.mjs";

const SECRET = "s3cret";

function reply(req, code, secret = SECRET, extra = Buffer.alloc(0)) {
  const hdr = Buffer.from([code, req[1], 0, 20 + extra.length]);
  const auth = crypto.createHash("md5").update(Buffer.concat([hdr, req.subarray(4, 20), extra, Buffer.from(secret)])).digest();
  return Buffer.concat([hdr, auth, extra]);
}

test("packet layout and authenticator", () => {
  const p = buildPacket(CODES.DISCONNECT_REQUEST, 7, { "User-Name": "jane" }, SECRET);
  assert.equal(p[0], 40);
  assert.equal(p[1], 7);
  assert.equal(p.readUInt16BE(2), p.length);
  assert.deepEqual([...p.subarray(20, 22)], [1, 6]);
  const recomputed = crypto.createHash("md5").update(Buffer.concat([p.subarray(0, 4), Buffer.alloc(16), p.subarray(20), Buffer.from(SECRET)])).digest();
  assert.ok(recomputed.equals(p.subarray(4, 20)));
});

test("response validation rejects forged, spoofed and malformed replies", () => {
  const req = buildPacket(CODES.DISCONNECT_REQUEST, 9, { "User-Name": "jane" }, SECRET);
  const ctx = { host: "10.255.0.2", port: 3799, secret: SECRET };
  const from = { address: "10.255.0.2", port: 3799 };
  assert.equal(validateResponse(reply(req, CODES.DISCONNECT_ACK), from, req, ctx), "ack");
  assert.equal(validateResponse(reply(req, CODES.DISCONNECT_NAK), from, req, ctx), "nak");
  assert.equal(validateResponse(reply(req, CODES.DISCONNECT_ACK, "wrong"), from, req, ctx), null, "bad authenticator");
  assert.equal(validateResponse(reply(req, CODES.DISCONNECT_ACK), { address: "10.255.0.9", port: 3799 }, req, ctx), null, "other router");
  assert.equal(validateResponse(reply(req, CODES.DISCONNECT_ACK), { address: "10.255.0.2", port: 4000 }, req, ctx), null, "other port");
  assert.equal(validateResponse(reply(req, CODES.COA_ACK), from, req, ctx), null, "unexpected code");
  const badId = reply(req, CODES.DISCONNECT_ACK); badId[1] = (badId[1] + 1) % 256;
  assert.equal(validateResponse(badId, from, req, ctx), null, "id mismatch");
  assert.equal(validateResponse(Buffer.alloc(10), from, req, ctx), null, "short");
  const badTlv = reply(req, CODES.DISCONNECT_ACK, SECRET, Buffer.from([18, 0]));
  assert.equal(validateResponse(badTlv, from, req, ctx), null, "malformed attribute");
  const lying = reply(req, CODES.DISCONNECT_ACK); lying.writeUInt16BE(500, 2);
  assert.equal(validateResponse(lying, from, req, ctx), null, "length beyond packet");
});

test("disconnect: ACK from a fake NAS; forged replies ignored until the real one", async () => {
  const nas = dgram.createSocket("udp4");
  await new Promise((r) => nas.bind(0, "127.0.0.1", r));
  nas.on("message", (msg, rinfo) => {
    nas.send(reply(msg, CODES.DISCONNECT_ACK, "forged-secret"), rinfo.port, rinfo.address); // attacker-style reply
    setTimeout(() => nas.send(reply(msg, CODES.DISCONNECT_ACK), rinfo.port, rinfo.address), 20);
  });
  const res = await disconnect({ host: "127.0.0.1", port: nas.address().port, secret: SECRET, username: "jane" });
  nas.close();
  assert.equal(res, "ack");
});

test("disconnect refuses bad inputs", async () => {
  await assert.rejects(disconnect({ host: "evil.example.com", secret: SECRET, username: "jane" }));
  await assert.rejects(disconnect({ host: "10.255.0.2", secret: SECRET, username: "a b\n" }));
});

test("wireguard peer + phone validation", () => {
  assert.ok(validPeer("xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=", "10.255.0.2"));
  assert.ok(!validPeer("--help", "10.255.0.2"), "option injection");
  assert.ok(!validPeer("xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=", "10.255.0.1"), "server address");
  assert.ok(!validPeer("xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=", "192.168.1.1"), "outside pool");
  assert.equal(toE164("0712345678"), "+254712345678");
  assert.equal(toE164("254112345678"), "+254112345678");
  assert.equal(toE164("12345"), null);
});
