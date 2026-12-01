// Minimal RADIUS Disconnect-Request (RFC 5176) client — no external radclient needed.
import dgram from "node:dgram";
import crypto from "node:crypto";

export const CODES = { DISCONNECT_REQUEST: 40, DISCONNECT_ACK: 41, DISCONNECT_NAK: 42, COA_REQUEST: 43, COA_ACK: 44, COA_NAK: 45 };
const ATTR = { "User-Name": 1, "Framed-IP-Address": 8, "Acct-Session-Id": 44 };

function encodeAttr(type, value) {
  const v = Buffer.isBuffer(value) ? value : Buffer.from(String(value), "utf8");
  if (v.length > 253) throw new Error("attribute too long");
  return Buffer.concat([Buffer.from([type, v.length + 2]), v]);
}

export function buildPacket(code, id, attrs, secret) {
  const body = Buffer.concat(
    Object.entries(attrs)
      .filter(([, v]) => v !== undefined && v !== null && v !== "")
      .map(([k, v]) => {
        if (k === "Framed-IP-Address") return encodeAttr(ATTR[k], Buffer.from(String(v).split(".").map(Number)));
        if (!(k in ATTR)) throw new Error(`unsupported attribute ${k}`);
        return encodeAttr(ATTR[k], v);
      }),
  );
  const length = 20 + body.length;
  const header = Buffer.alloc(4);
  header.writeUInt8(code, 0);
  header.writeUInt8(id, 1);
  header.writeUInt16BE(length, 2);
  // Request Authenticator = MD5(Code+ID+Length+16 zero octets+Attributes+Secret)
  const auth = crypto.createHash("md5")
    .update(Buffer.concat([header, Buffer.alloc(16), body, Buffer.from(secret)]))
    .digest();
  return Buffer.concat([header, auth, body]);
}

/** Send a Disconnect-Request; resolves to "ack" | "nak" | throws on timeout. */
export function disconnect({ host, port = 3799, secret, username, sessionId, framedIp, timeoutMs = 3000, retries = 2 }) {
  return new Promise((resolve, reject) => {
    const id = crypto.randomInt(0, 256);
    const pkt = buildPacket(CODES.DISCONNECT_REQUEST, id, {
      "User-Name": username, "Acct-Session-Id": sessionId, "Framed-IP-Address": framedIp,
    }, secret);
    const sock = dgram.createSocket("udp4");
    let tries = 0, timer;
    const done = (fn, v) => { clearTimeout(timer); sock.close(); fn(v); };
    const send = () => {
      if (tries++ > retries) return done(reject, new Error(`timeout contacting ${host}:${port}`));
      sock.send(pkt, port, host);
      timer = setTimeout(send, timeoutMs);
    };
    sock.on("message", (msg) => {
      if (msg.readUInt8(1) !== id) return;
      const code = msg.readUInt8(0);
      // verify Response Authenticator = MD5(Code+ID+Length+RequestAuth+Attributes+Secret)
      const expected = crypto.createHash("md5")
        .update(Buffer.concat([msg.subarray(0, 4), pkt.subarray(4, 20), msg.subarray(20), Buffer.from(secret)]))
        .digest();
      if (!expected.equals(msg.subarray(4, 20))) return; // forged/garbled, keep waiting
      done(resolve, code === CODES.DISCONNECT_ACK ? "ack" : "nak");
    });
    sock.on("error", (e) => done(reject, e));
    send();
  });
}
