import { spawn } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveOptionalProxy } from '../shared/proxy-helper.mjs';

const root = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.dirname(root);
const settingsPath = path.join(root, 'settings.json');
const settings = JSON.parse(readFileSync(settingsPath, 'utf8'));
const config = path.join(root, 'worker', 'wrangler.jsonc');

if (!existsSync(config)) {
  throw new Error('Missing worker/wrangler.jsonc. Copy worker/wrangler.example.jsonc to worker/wrangler.jsonc first.');
}

const cli = path.join(repoRoot, 'node_modules', 'wrangler', 'bin', 'wrangler.js');
if (!existsSync(cli)) {
  throw new Error('Wrangler not found. Run "npm install" at the repository root first.');
}

const proxyUrl = resolveOptionalProxy(settings);
const env = {
  ...process.env,
  WRANGLER_SEND_METRICS: 'false',
  NO_PROXY: '127.0.0.1,localhost',
  ...(proxyUrl ? { HTTPS_PROXY: proxyUrl, HTTP_PROXY: proxyUrl } : {}),
};

if (proxyUrl) {
  console.log(`Deployment proxy: ${proxyUrl}`);
}

async function wrangler(args, input) {
  return new Promise((resolve, reject) => {
    const p = spawn(process.execPath, [cli, ...args], { env, stdio: ['pipe', 'pipe', 'pipe'] });
    let output = '';
    p.stdout.on('data', (chunk) => { output += chunk; });
    p.stderr.on('data', (chunk) => { output += chunk; });
    if (input) p.stdin.end(input);
    else p.stdin.end();
    p.on('exit', (code) => {
      if (code !== 0) {
        console.error(
          output
            .replace(/\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b/gi, '[redacted-id]')
            .replace(/\b[0-9a-f]{32}\b/gi, '[redacted-id]'),
        );
        reject(new Error('Wrangler operation failed'));
      } else {
        resolve(output);
      }
    });
  });
}

if (!process.env.CLAUDE_BRIDGE_TOKEN) {
  throw new Error('Missing CLAUDE_BRIDGE_TOKEN environment variable.');
}

const deployment = await wrangler(['deploy', '--config', config]);
const url = deployment.match(/https:\/\/[a-z0-9-]+\.[a-z0-9-]+\.workers\.dev/)?.[0];
if (!url) {
  throw new Error('Worker URL missing from Wrangler deploy output.');
}

await wrangler(['secret', 'bulk', '--config', config], JSON.stringify({ BRIDGE_TOKEN: process.env.CLAUDE_BRIDGE_TOKEN }));

settings.bridgeUrl = url.replace(/^http/, 'ws') + '/_bridge/connect';
if (!settings.publicBaseUrl || settings.publicBaseUrl.includes('example.com')) {
  settings.publicBaseUrl = url;
}
writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + '\n');

const report = {
  workersDevUrl: url,
  publicMcpUrl: settings.publicBaseUrl.replace(/\/+$/, '') + '/mcp',
  secretConfigured: true,
  transport: 'HTTPS WebSocket on port 443',
};
writeFileSync(path.join(root, 'deployment.json'), JSON.stringify(report, null, 2) + '\n');
console.log(JSON.stringify(report, null, 2));
