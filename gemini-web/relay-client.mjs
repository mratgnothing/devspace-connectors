import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { WebSocket, ProxyAgent } from 'undici';
import { resolveOptionalProxy } from '../shared/proxy-helper.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const settings = JSON.parse(readFileSync(path.join(here, 'settings.json'), 'utf8'));

class RelayProxyAgent extends ProxyAgent {
  get webSocketOptions() {
    return { ...super.webSocketOptions, maxPayloadSize: 2 * 1024 * 1024 };
  }
}

if (!process.env.GEMINI_BRIDGE_TOKEN) {
  throw new Error('Bridge credential missing (GEMINI_BRIDGE_TOKEN).');
}

const remote = process.env.GEMINI_BRIDGE_URL ?? `${settings.publicBaseUrl.replace(/^http/, 'ws')}/_bridge/connect`;
const active = new Map();
let reconnect = 1000;
let stopping = false;
let current;
let retry;

const ALLOWED_PATH_RE = /^\/(?:mcp\/?|authorize|token|register|revoke|healthz|\.well-known\/(?:oauth-authorization-server|oauth-protected-resource|openid-configuration)(?:\/mcp)?)(?:\?|$)/;
const RESPONSE_HEADERS = [
  'content-type',
  'www-authenticate',
  'location',
  'mcp-session-id',
  'cache-control',
  'allow',
  'access-control-allow-origin',
  'access-control-allow-methods',
  'access-control-allow-headers',
  'access-control-expose-headers',
  'vary',
];

function scheduleReconnect() {
  if (stopping) return;
  console.log('Cloudflare HTTPS bridge reconnecting...');
  clearTimeout(retry);
  retry = setTimeout(connect, reconnect);
  reconnect = Math.min(reconnect * 2, 30000);
}

function connect() {
  if (stopping) return;
  const proxyUrl = resolveOptionalProxy(settings);
  const dispatcher = proxyUrl ? new RelayProxyAgent({ uri: proxyUrl, connectTimeout: 20000 }) : undefined;
  const wsOptions = {
    headers: { authorization: `Bearer ${process.env.GEMINI_BRIDGE_TOKEN}` },
    ...(dispatcher ? { dispatcher } : {}),
  };

  const ws = new WebSocket(remote, wsOptions);
  ws.binaryType = 'arraybuffer';
  current = ws;
  let heartbeat;
  let pongAt = Date.now();
  const handshake = setTimeout(() => ws.close(), 20000);

  ws.addEventListener('open', () => {
    clearTimeout(handshake);
    reconnect = 1000;
    pongAt = Date.now();
    console.log(proxyUrl ? `Cloudflare HTTPS bridge connected via proxy ${proxyUrl}` : 'Cloudflare HTTPS bridge connected directly');
    heartbeat = setInterval(() => {
      if (Date.now() - pongAt > 65000) {
        ws.close();
        return;
      }
      if (ws.readyState === WebSocket.OPEN) ws.send('ping');
    }, 20000);
  });

  ws.addEventListener('message', async (event) => {
    const raw = typeof event.data === 'string' ? event.data : Buffer.from(event.data);
    if (raw.toString() === 'pong') {
      pongAt = Date.now();
      return;
    }
    let data;
    try {
      data = JSON.parse(raw.toString());
    } catch {
      return;
    }
    if (data.type === 'cancel') {
      active.get(data.id)?.abort();
      return;
    }
    if (data.type !== 'request') return;
    if (!ALLOWED_PATH_RE.test(data.path)) return;

    const controller = new AbortController();
    active.set(data.id, controller);
    const timeout = setTimeout(() => controller.abort(), 240000);
    const send = (value) => {
      if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ id: data.id, ...value }));
    };

    try {
      const response = await fetch(`http://127.0.0.1:${settings.port}${data.path}`, {
        method: data.method,
        headers: data.headers,
        body: ['GET', 'HEAD'].includes(data.method) ? undefined : Buffer.from(data.body, 'base64'),
        redirect: 'manual',
        signal: controller.signal,
      });
      send({
        type: 'headers',
        status: response.status,
        headers: Object.fromEntries(
          RESPONSE_HEADERS.filter((key) => response.headers.has(key)).map((key) => [key, response.headers.get(key)]),
        ),
      });
      if (response.body && data.method !== 'HEAD') {
        for await (const chunk of response.body) {
          for (let i = 0; i < chunk.length; i += 32768) {
            if (ws.bufferedAmount > 4 * 1024 * 1024) throw new Error('Backpressure limit');
            send({ type: 'chunk', body: Buffer.from(chunk.subarray(i, i + 32768)).toString('base64') });
          }
        }
      }
      send({ type: 'end' });
    } catch {
      send({ type: 'error' });
    } finally {
      clearTimeout(timeout);
      active.delete(data.id);
    }
  });

  ws.addEventListener('error', () => {});
  ws.addEventListener('close', () => {
    clearTimeout(handshake);
    clearInterval(heartbeat);
    if (dispatcher) dispatcher.destroy().catch(() => {});
    for (const controller of active.values()) controller.abort();
    active.clear();
    scheduleReconnect();
  });
}

connect();
for (const event of ['SIGTERM', 'SIGINT']) {
  process.on(event, () => {
    stopping = true;
    clearTimeout(retry);
    current?.close();
    for (const controller of active.values()) controller.abort();
    setTimeout(() => process.exit(0), 100);
  });
}
