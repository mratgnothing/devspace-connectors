/**
 * Resolve an optional outbound HTTP(S) proxy URL from settings or standard
 * environment variables. Returns null for direct connections.
 */
export function resolveOptionalProxy(settings = {}) {
  const candidates = [
    settings?.httpProxy,
    process.env.DEVSPACE_HTTP_PROXY,
    process.env.HTTPS_PROXY,
    process.env.https_proxy,
    process.env.HTTP_PROXY,
    process.env.http_proxy,
  ];
  for (const raw of candidates) {
    if (typeof raw !== 'string') continue;
    const trimmed = raw.trim();
    if (!trimmed) continue;
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
        return parsed.toString().replace(/\/+$/, '');
      }
    } catch {
      // Ignore malformed proxy values and continue checking fallbacks.
    }
  }
  return null;
}
