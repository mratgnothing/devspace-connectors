import path from 'node:path';
import { pathToFileURL } from 'node:url';
import {
  TUNNEL_NOAUTH_MODE,
  applyTunnelNoAuthToApp,
  assertTunnelNoAuthHost,
  installTunnelNoAuthProviderPatch,
  resolveAuthMode,
} from './tunnel-noauth.mjs';

const packageRoot = process.env.DEVSPACE_PACKAGE_ROOT;
if (!packageRoot) {
  throw new Error('Missing DEVSPACE_PACKAGE_ROOT environment variable.');
}

const devspaceServerModule = pathToFileURL(path.join(packageRoot, 'dist', 'server.js')).href;
const oauthProviderModule = pathToFileURL(path.join(packageRoot, 'dist', 'oauth-provider.js')).href;

const [{ createServer }, { SingleUserOAuthProvider }] = await Promise.all([
  import(devspaceServerModule),
  import(oauthProviderModule),
]);

const authMode = resolveAuthMode(
  process.env.DEVSPACE_AUTH_MODE,
  process.env.DEVSPACE_TUNNEL_NO_AUTH === '1',
);

let internalTunnelToken;
if (authMode === TUNNEL_NOAUTH_MODE) {
  internalTunnelToken = installTunnelNoAuthProviderPatch(SingleUserOAuthProvider);
}

const { app, config, close } = createServer();
if (authMode === TUNNEL_NOAUTH_MODE) {
  assertTunnelNoAuthHost(config.host);
  const patchResult = applyTunnelNoAuthToApp(app, internalTunnelToken);
  if (patchResult.oauthRoutersRemoved < 1) {
    close();
    throw new Error('DevSpace OAuth routes were not found; refusing a partial tunnel-noauth startup.');
  }
}

const httpServer = app.listen(config.port, config.host, () => {
  console.log(`ChatGPT DevSpace listening on http://${config.host}:${config.port}/mcp`);
  console.log(`auth mode: ${authMode}`);
  if (authMode === TUNNEL_NOAUTH_MODE) {
    console.log('outer access control: OpenAI Secure MCP Tunnel; app-level OAuth disabled');
    console.log('network guard: IPv4 loopback only (127.0.0.1)');
  }
});

const shutdown = () => {
  httpServer.close(() => {
    close();
    process.exit(0);
  });
};

process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
