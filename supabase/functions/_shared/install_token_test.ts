import { reusableToken } from "./install_token.ts";

function assert(c: unknown, m: string) {
  if (!c) throw new Error(m);
}

Deno.test("an install link is reused only while it has a useful amount of time left", () => {
  const now = Date.parse("2027-01-01T00:00:00Z");
  const token = "0123456789abcdef0123456789abcdef0123";
  const at = (hours: number) => new Date(now + hours * 3600_000).toISOString();
  assert(reusableToken(token, at(23), now) === token, "fresh link is kept");
  assert(reusableToken(token, at(0.5), now) === null, "nearly expired link is replaced");
  assert(reusableToken(token, at(-1), now) === null, "expired link is replaced");
  assert(reusableToken(token, null, now) === null, "never-issued token is replaced");
});
