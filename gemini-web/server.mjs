import { createRequire } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const packageRoot = process.env.GEMINI_DEVSPACE_PACKAGE_ROOT;
if (!packageRoot || !process.env.DEVSPACE_OAUTH_OWNER_TOKEN) {
  throw new Error('Missing service configuration (GEMINI_DEVSPACE_PACKAGE_ROOT / DEVSPACE_OAUTH_OWNER_TOKEN).');
}

const requireFromPackage = createRequire(path.join(packageRoot, 'package.json'));
const express = requireFromPackage('express');
const { createServer } = await import(pathToFileURL(path.join(packageRoot, 'dist', 'server.js')).href);

const { app: devspaceApp, config, close } = createServer();
if (config.host !== '127.0.0.1') {
  close();
  throw new Error(`Refusing non-loopback host: ${config.host}`);
}

const publicBase = config.publicBaseUrl.replace(/\/+$/, '');
const canonicalResource = `${publicBase}/mcp`;
const defaultScope = config.oauth.scopes.join(' ') || 'devspace';
const LOOPBACK_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]']);

function normalizeResource(value) {
  if (typeof value !== 'string' || !value.trim()) {
    return canonicalResource;
  }
  const trimmed = value.trim().replace(/\/+$/, '');
  if (trimmed === publicBase || trimmed === canonicalResource) {
    return canonicalResource;
  }
  return value.trim();
}

function normalizeAuthorizeScope(value) {
  if (typeof value !== 'string' || !value.trim()) {
    return defaultScope;
  }
  return value.trim();
}

function parseBasicAuth(header) {
  if (typeof header !== 'string' || !header.startsWith('Basic ')) {
    return null;
  }
  const encoded = header.slice(6).trim();
  if (!encoded) {
    return null;
  }
  const decoded = Buffer.from(encoded, 'base64').toString('utf8');
  const idx = decoded.indexOf(':');
  if (idx === -1) {
    return null;
  }
  const decodePart = (part) => {
    try {
      return decodeURIComponent(part.replace(/\+/g, ' '));
    } catch {
      return part;
    }
  };
  return {
    clientId: decodePart(decoded.slice(0, idx)),
    clientSecret: decodePart(decoded.slice(idx + 1)),
  };
}

const outer = express();

// 1. Metadata-only finish logging (never log queries, auth headers, tokens, passwords, or bodies).
outer.use((req, res, next) => {
  let reqPath = '/';
  try {
    reqPath = new URL(req.originalUrl || req.url, 'http://127.0.0.1').pathname;
  } catch {
    reqPath = '/';
  }
  if (['/register', '/authorize', '/token', '/revoke'].includes(reqPath)) {
    const origJson = res.json.bind(res);
    res.json = (body) => {
      if (res.statusCode >= 400 && body && typeof body === 'object' && typeof body.error === 'string') {
        res.locals.oauthError = body.error.slice(0, 64);
      }
      return origJson(body);
    };
  }
  res.on('finish', () => {
    const hosts = Array.isArray(res.locals.redirectHosts) && res.locals.redirectHosts.length > 0
      ? ` redirectHosts=[${res.locals.redirectHosts.join(',')}]`
      : '';
    const errPart = res.locals.oauthError ? ` err=${res.locals.oauthError}` : '';
    console.log(`[${new Date().toISOString()}] ${req.method} ${reqPath} -> ${res.statusCode}${errPart}${hosts}`);
  });
  next();
});

// 2. CORS headers and OPTIONS preflight for browser/cloud MCP clients.
outer.use((req, res, next) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Expose-Headers', 'MCP-Session-Id, WWW-Authenticate');
  if (req.method === 'OPTIONS') {
    res.setHeader('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS, HEAD');
    res.setHeader(
      'Access-Control-Allow-Headers',
      'Authorization, Content-Type, Accept, MCP-Protocol-Version, MCP-Session-Id, Last-Event-ID',
    );
    res.setHeader('Access-Control-Max-Age', '600');
    res.sendStatus(204);
    return;
  }
  next();
});

// 3. Path normalization before Express 5 routing/query parsing.
outer.use((req, _res, next) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  let changed = false;
  if (u.pathname === '/mcp/') {
    u.pathname = '/mcp';
    changed = true;
  } else if (u.pathname === '/.well-known/oauth-protected-resource') {
    u.pathname = '/.well-known/oauth-protected-resource/mcp';
    changed = true;
  } else if (
    u.pathname === '/.well-known/oauth-authorization-server/mcp' ||
    u.pathname === '/.well-known/openid-configuration' ||
    u.pathname === '/.well-known/openid-configuration/mcp'
  ) {
    u.pathname = '/.well-known/oauth-authorization-server';
    changed = true;
  }
  if (changed) {
    req.url = u.pathname + u.search;
  }
  next();
});

// 4. Augment OAuth Authorization Server metadata to advertise client_secret_basic.
outer.use('/.well-known/oauth-authorization-server', (req, res, next) => {
  if (req.method === 'GET') {
    const origJson = res.json.bind(res);
    res.json = (body) => {
      if (body && typeof body === 'object' && !Array.isArray(body)) {
        body = {
          ...body,
          token_endpoint_auth_methods_supported: ['client_secret_basic', 'client_secret_post', 'none'],
          revocation_endpoint_auth_methods_supported: ['client_secret_basic', 'client_secret_post', 'none'],
        };
      }
      return origJson(body);
    };
  }
  next();
});

// 5. DCR compatibility: enforce HTTPS on non-loopback redirect_uris and default omitted auth method to client_secret_basic.
outer.post('/register', express.json(), (req, res, next) => {
  const body = req.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    next();
    return;
  }
  if (Array.isArray(body.redirect_uris)) {
    const hosts = [];
    for (const rawUri of body.redirect_uris) {
      let parsed;
      try {
        parsed = new URL(String(rawUri));
      } catch {
        res.status(400).json({
          error: 'invalid_client_metadata',
          error_description: 'redirect_uri must be a valid URL',
        });
        return;
      }
      hosts.push(parsed.hostname);
      if (!LOOPBACK_HOSTS.has(parsed.hostname) && parsed.protocol !== 'https:') {
        res.locals.redirectHosts = hosts;
        res.status(400).json({
          error: 'invalid_client_metadata',
          error_description: 'Non-loopback redirect_uri must use https',
        });
        return;
      }
    }
    res.locals.redirectHosts = hosts;
  }
  if (!body.token_endpoint_auth_method) {
    body.token_endpoint_auth_method = 'client_secret_basic';
  }
  next();
});

// 6. Normalize omitted/trailing-slash resource and omitted/blank scope on GET /authorize via req.url rewrite.
outer.get('/authorize', (req, res, next) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  const rawResource = u.searchParams.get('resource');
  const normResource = normalizeResource(rawResource ?? undefined);
  if (normResource !== rawResource) {
    u.searchParams.set('resource', normResource);
  }
  const rawScope = u.searchParams.get('scope');
  const normScope = normalizeAuthorizeScope(rawScope ?? undefined);
  if (normScope !== rawScope) {
    u.searchParams.set('scope', normScope);
  }
  const rawRedirect = u.searchParams.get('redirect_uri');
  if (rawRedirect) {
    try {
      res.locals.redirectHosts = [new URL(rawRedirect).hostname];
    } catch {
      // Ignore malformed redirect_uri here; downstream OAuth handler reports the error.
    }
  }
  req.url = u.pathname + u.search;
  next();
});

// 7. Normalize omitted/trailing-slash resource and omitted/blank scope on POST /authorize.
outer.post('/authorize', express.urlencoded({ extended: false }), (req, res, next) => {
  if (!req.body || typeof req.body !== 'object') {
    req.body = {};
  }
  req.body.resource = normalizeResource(req.body.resource);
  req.body.scope = normalizeAuthorizeScope(req.body.scope);
  if (typeof req.body.redirect_uri === 'string' && req.body.redirect_uri) {
    try {
      res.locals.redirectHosts = [new URL(req.body.redirect_uri).hostname];
    } catch {
      // Ignore malformed redirect_uri here.
    }
  }
  next();
});

// 8. Support HTTP Basic client auth (client_secret_basic) and resource normalization on /token and /revoke.
outer.post(['/token', '/revoke'], express.urlencoded({ extended: false }), (req, _res, next) => {
  if (!req.body || typeof req.body !== 'object') {
    req.body = {};
  }
  const creds = parseBasicAuth(req.headers.authorization);
  if (creds) {
    if (req.body.client_id === undefined && creds.clientId) {
      req.body.client_id = creds.clientId;
    }
    if (req.body.client_secret === undefined && creds.clientSecret !== '') {
      req.body.client_secret = creds.clientSecret;
    }
    delete req.headers.authorization;
  }
  if (req.path === '/token') {
    req.body.resource = normalizeResource(req.body.resource);
    if (typeof req.body.scope === 'string' && !req.body.scope.trim()) {
      delete req.body.scope;
    }
  }
  next();
});

// Handle malformed JSON/urlencoded bodies cleanly without stack traces.
outer.use((err, _req, res, next) => {
  if (err && err.type === 'entity.parse.failed') {
    res.status(400).json({ error: 'invalid_request', error_description: 'Malformed request body' });
    return;
  }
  next(err);
});

outer.use((req, res) => devspaceApp(req, res));

const listener = outer.listen(config.port, config.host, () => {
  console.log(`Gemini DevSpace: loopback listener ready on http://${config.host}:${config.port}; OAuth enabled`);
});
listener.on('error', (error) => {
  console.error(error.code ?? 'LISTEN_FAILED');
  close();
  process.exit(1);
});
for (const event of ['SIGTERM', 'SIGINT']) {
  process.on(event, () => listener.close(() => {
    close();
    process.exit(0);
  }));
}
