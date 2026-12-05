import { randomUUID } from 'node:crypto';

export const TUNNEL_NOAUTH_MODE = 'tunnel-noauth';

const activeInternalTokens = new Set();
const patchedProviderPrototypes = new WeakSet();

export function resolveAuthMode(value, legacyNoAuth = false) {
  const normalized = String(value ?? '').trim().toLowerCase();
  if (!normalized) return legacyNoAuth ? TUNNEL_NOAUTH_MODE : TUNNEL_NOAUTH_MODE;
  if (normalized === TUNNEL_NOAUTH_MODE || normalized === 'oauth') return normalized;
  throw new Error(`Unsupported DEVSPACE_AUTH_MODE: ${value}. Expected tunnel-noauth or oauth.`);
}

export function assertTunnelNoAuthHost(host) {
  if (host !== '127.0.0.1') {
    throw new Error(`tunnel-noauth requires HOST=127.0.0.1; refusing to listen on ${host || '<empty>'}`);
  }
}

export function installTunnelNoAuthProviderPatch(SingleUserOAuthProvider) {
  const prototype = SingleUserOAuthProvider?.prototype;
  if (!prototype || typeof prototype.verifyAccessToken !== 'function') {
    throw new Error('DevSpace OAuth provider is incompatible with tunnel-noauth mode.');
  }

  if (!patchedProviderPrototypes.has(prototype)) {
    const originalVerifyAccessToken = prototype.verifyAccessToken;
    prototype.verifyAccessToken = async function verifyTunnelInternalToken(token) {
      if (!activeInternalTokens.has(token)) {
        return originalVerifyAccessToken.call(this, token);
      }
      return {
        token,
        clientId: 'openai-secure-mcp-tunnel',
        scopes: [...this.config.scopes],
        expiresAt: Math.floor(Date.now() / 1000) + 3600,
        resource: this.resourceServerUrl,
      };
    };
    patchedProviderPrototypes.add(prototype);
  }

  const token = `tunnel-internal-${randomUUID()}`;
  activeInternalTokens.add(token);
  return token;
}

function routePaths(layer) {
  const paths = [];
  if (layer?.route?.path) paths.push(String(layer.route.path));
  for (const nested of layer?.handle?.stack ?? []) {
    if (nested?.route?.path) paths.push(String(nested.route.path));
  }
  return paths;
}

function isOAuthRouter(layer) {
  const paths = routePaths(layer);
  if (paths.some((p) => /(?:oauth|authorize|register|revoke|token|\.well-known)/i.test(p))) return true;

  const children = layer?.handle?.stack;
  return (
    layer?.name === 'router' &&
    Array.isArray(children) &&
    children.length >= 4 &&
    children.every((child) => child?.name === 'router' && Array.isArray(child?.handle?.stack))
  );
}

function isMcpRoute(layer) {
  const routePath = layer?.route?.path;
  return routePath === '/mcp' || (Array.isArray(routePath) && routePath.includes('/mcp'));
}

export function applyTunnelNoAuthToApp(app, internalToken) {
  const router = app?.router ?? app?._router;
  if (!router || !Array.isArray(router.stack)) {
    throw new Error('DevSpace Express router is incompatible with tunnel-noauth mode.');
  }

  const before = router.stack.length;
  router.stack = router.stack.filter((layer) => !isOAuthRouter(layer));
  const oauthRoutersRemoved = before - router.stack.length;

  const mcpLayer = router.stack.find(isMcpRoute);
  const handlers = mcpLayer?.route?.stack;
  if (!Array.isArray(handlers) || handlers.length === 0 || handlers.some((h) => typeof h.handle !== 'function')) {
    throw new Error('DevSpace /mcp route was not found; tunnel-noauth was not installed.');
  }

  for (const handler of handlers) {
    const originalMcpHandler = handler.handle;
    handler.handle = function tunnelNoAuthMcpHandler(req, res, next) {
      req.headers.authorization = `Bearer ${internalToken}`;
      return originalMcpHandler.call(this, req, res, next);
    };
  }

  return { oauthRoutersRemoved, mcpHandlersPatched: handlers.length };
}
