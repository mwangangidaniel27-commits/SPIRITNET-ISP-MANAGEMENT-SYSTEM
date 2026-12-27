/** A router's install token is shown again while it has at least this long left to live. */
const MIN_REMAINING_MS = 3600_000;

export function reusableToken(token: string | null, expiresAt: string | null, now = Date.now()): string | null {
  if (!token || !expiresAt) return null;
  return Date.parse(expiresAt) - now >= MIN_REMAINING_MS ? token : null;
}
