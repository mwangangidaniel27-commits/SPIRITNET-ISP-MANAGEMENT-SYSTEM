import { test } from "node:test";
import assert from "node:assert/strict";
import dgram from "node:dgram";
import crypto from "node:crypto";
import { buildPacket, disconnect, CODES } from "../src/radius.mjs";

test("packet layout and authenticator", () => {
  const p = buildPacket(CODES.DISCONNECT_REQUEST, 7, { "User-Name": "jane" }, "s3cret");
  assert.equal(p[0], 40);
  assert.equal(p[1], 7);
  assert.equal(p.readUInt16BE(2), p.length);
  assert.deepEqual([...p.subarray(20, 22)], [1, 6]); // User-Name, len 6
  const recomputed = crypto.createHash("md5")
    .update(Buffer.concat([p.subarray(0, 4), Buffer.alloc(16), p.subarray(20), Buffer.from("s3cret")])).digest();
  assert.ok(recomputed.equals(p.subarray(4, 20)));
});

test("disconnect gets ACK from a fake NAS", async () => {
  const secret = "s3cret";
  const nas = dgram.createSocket("udp4");
  await new Promise((r) => nas.bind(0, "127.0.0.1", r));
  nas.on("message", (msg, rinfo) => {
    const hdr = Buffer.from([CODES.DISCONNECT_ACK, msg[1], 0, 20]);
    const auth = crypto.createHash("md5").update(Buffer.concat([hdr, msg.subarray(4, 20), Buffer.from(secret)])).digest();
    nas.send(Buffer.concat([hdr, auth]), rinfo.port, rinfo.address);
  });
  const res = await disconnect({ host: "127.0.0.1", port: nas.address().port, secret, username: "jane" });
  nas.close();
  assert.equal(res, "ack");
});
