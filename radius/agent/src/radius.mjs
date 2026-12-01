// Minimal RADIUS Disconnect-Request (RFC 5176) client — no external radclient needed.
import dgram from "node:dgram";
import crypto from "node:crypto";

export const CODES = { DISCONNECT_REQUEST: 40, DISCONNECT_ACK: 41, DISCONNECT_NAK: 42, COA_REQUEST: 43, COA_ACK: 44, COA_NAK: 45 };
const ATTR = { "User-Name": 1, "Framed-IP-Address": 8, "Acct-Session-Id": 44, "Message-Authenticator": 80 };
const IPV4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;

function encodeAttr(type, value) {
  const v = Buffer.isBuffer(value) ? value : Buffer.from(String(value), "utf8");
  if (v.length < 1 || v.length > 253) throw new Error("attribute length out of range");
  return Buffer.concat([Buffer.from([type, v.length + 2]), v]);
}

export function buildPacket(code, id, attrs, secret) {
  if (!secret) throw new Error("secret required");
  const body = Buffer.concat(
    Object.entries(attrs)
      .filter(([, v]) => v !== undefined && v !== null && v !== "")
      .map(([k, v]) => {
        if (!(k in ATTR)) throw new Error(`unsupported attribute ${k}`);
        if (k === "Framed-IP-Address") {
          const m = String(v).match(IPV4);
          if (!m || m.slice(1).some((o) => Number(o) > 255)) throw new Error("bad Framed-IP-Address");
          return encodeAttr(ATTR[k], Buffer.from(m.slice(1).map(Number)));
        }
        return encodeAttr(ATTR[k], v);
      }),
  );
  const length = 20 + body.length;
  if (length > 4096) throw new Error("packet too large");
  const header = Buffer.alloc(4);
  header.writeUInt8(code, 0);
  header.writeUInt8(id, 1);
  header.writeUInt16BE(length, 2);
  // Request Authenticator = MD5(Code+ID+Length+16 zero octets+Attributes+Secret)
  const auth = crypto.createHash("md5").update(Buffer.concat([header, Buffer.alloc(16), body, Buffer.from(secret)])).digest();
  return Buffer.concat([header, auth, body]);
}

/**
 * Validate a reply to `request`. Returns "ack" | "nak" or null if the packet must be ignored:
 * wrong source, wrong id, bad length, unexpected code, or Response Authenticator mismatch.
 */
export function validateResponse(msg, rinfo, request, { host, port, secret }) {
  if (rinfo.address !== host || rinfo.port !== port) return null;
  if (msg.length < 20) return null;
  const declared = msg.readUInt16BE(2);
  if (declared < 20 || declared > msg.length || declared > 4096) return null;
  const pkt = msg.subarray(0, declared);
  if (pkt.readUInt8(1) !== request.readUInt8(1)) return null;
  const code = pkt.readUInt8(0);
  if (code !== CODES.DISCONNECT_ACK && code !== CODES.DISCONNECT_NAK) return null;
  // attributes must be well-formed TLVs
  for (let i = 20; i < declared; ) {
    const len = pkt.readUInt8(i + 1);
    if (len < 2 || i + len > declared) return null;
    i += len;
  }
  // Response Authenticator = MD5(Code+ID+Length+RequestAuth+Attributes+Secret)
  const expected = crypto.createHash("md5")
    .update(Buffer.concat([pkt.subarray(0, 4), request.subarray(4, 20), pkt.subarray(20), Buffer.from(secret)]))
    .digest();
  if (!crypto.timingSafeEqual(expected, pkt.subarray(4, 20))) return null;
  return code === CODES.DISCONNECT_ACK ? "ack" : "nak";
}

/** Send a Disconnect-Request; resolves to "ack" | "nak", rejects on timeout. */
export function disconnect({ host, port = 3799, secret, username, sessionId, framedIp, timeoutMs = 3000, retries = 2 }) {
  return new Promise((resolve, reject) => {
    if (!IPV4.test(host)) return reject(new Error("invalid NAS address"));
    if (!/^[A-Za-z0-9._@-]{1,64}$/.test(String(username))) return reject(new Error("invalid username"));
    const id = crypto.randomInt(0, 256);
    const pkt = buildPacket(CODES.DISCONNECT_REQUEST, id, { "User-Name": username, "Acct-Session-Id": sessionId, "Framed-IP-Address": framedIp }, secret);
    const sock = dgram.createSocket("udp4");
    let tries = 0, timer, finished = false;
    const done = (fn, v) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      sock.close();
      fn(v);
    };
    const send = () => {
      if (tries++ > retries) return done(reject, new Error(`timeout contacting ${host}:${port}`));
      sock.send(pkt, port, host);
      timer = setTimeout(send, timeoutMs);
    };
    sock.on("message", (msg, rinfo) => {
      const verdict = validateResponse(msg, rinfo, pkt, { host, port, secret });
      if (verdict) done(resolve, verdict); // anything invalid is ignored; keep waiting
    });
    sock.on("error", (e) => done(reject, e));
    send();
  });
}
