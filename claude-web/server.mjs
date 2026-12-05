import path from 'node:path';
import { pathToFileURL } from 'node:url';

const packageRoot = process.env.CLAUDE_DEVSPACE_PACKAGE_ROOT;
if (!packageRoot || !process.env.DEVSPACE_OAUTH_OWNER_TOKEN) {
  throw new Error('Missing service configuration (CLAUDE_DEVSPACE_PACKAGE_ROOT / DEVSPACE_OAUTH_OWNER_TOKEN).');
}

const { createServer } = await import(pathToFileURL(path.join(packageRoot, 'dist', 'server.js')).href);
const { app, config, close } = createServer();
if (config.host !== '127.0.0.1') {
  close();
  throw new Error(`Refusing non-loopback host: ${config.host}`);
}

const listener = app.listen(config.port, config.host, () => {
  console.log(`Claude DevSpace: loopback listener ready on http://${config.host}:${config.port}; OAuth enabled`);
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
