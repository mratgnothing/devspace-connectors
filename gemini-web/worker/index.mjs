import { DurableObject } from 'cloudflare:workers';

const REQUEST_HEADERS = [
  'accept',
  'content-type',
  'authorization',
  'mcp-session-id',
  'mcp-protocol-version',
  'last-event-id',
  'origin',
  'access-control-request-method',
  'access-control-request-headers',
];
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
const ALLOWED_PATH_RE = /^\/(?:mcp\/?|authorize|token|register|revoke|healthz|\.well-known\/(?:oauth-authorization-server|oauth-protected-resource|openid-configuration)(?:\/mcp)?|_bridge\/(?:connect|ready))$/;
const MAX_BODY = 1024 * 1024;
const MAX_RESPONSE = 4 * 1024 * 1024;

function sameSecret(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function base64(bytes) {
  let value = '';
  for (let i = 0; i < bytes.length; i += 8192) {
    value += String.fromCharCode(...bytes.subarray(i, i + 8192));
  }
  return btoa(value);
}

function decode(value) {
  return Uint8Array.from(atob(value), (c) => c.charCodeAt(0));
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (!ALLOWED_PATH_RE.test(path)) {
      return new Response('Not found', { status: 404 });
    }
    return env.RELAY.get(env.RELAY.idFromName('gemini-devspace')).fetch(request);
  },
};

export class Relay extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.pending = new Map();
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('ping', 'pong'));
  }

  async fetch(request) {
    const url = new URL(request.url);
    if (url.pathname === '/_bridge/connect') {
      if (!sameSecret(request.headers.get('authorization'), `Bearer ${this.env.BRIDGE_TOKEN ?? ''}`) || !this.env.BRIDGE_TOKEN) {
        return new Response('Unauthorized', { status: 401 });
      }
      if (request.headers.get('upgrade')?.toLowerCase() !== 'websocket') {
        return new Response('WebSocket required', { status: 426 });
      }
      for (const old of this.ctx.getWebSockets('bridge')) old.close(1000, 'Reconnected');
      const pair = new WebSocketPair();
      this.ctx.acceptWebSocket(pair[1], ['bridge']);
      return new Response(null, { status: 101, webSocket: pair[0] });
    }

    const bridge = this.ctx.getWebSockets('bridge').find((ws) => ws.readyState === WebSocket.OPEN);
    if (url.pathname === '/_bridge/ready') {
      return Response.json(
        { connected: Boolean(bridge) },
        { status: bridge ? 200 : 503, headers: { 'cache-control': 'no-store' } },
      );
    }
    if (!bridge) {
      return new Response('Local connector is offline', { status: 503, headers: { 'retry-after': '10' } });
    }
    if (this.pending.size >= 16) {
      return new Response('Busy', { status: 503 });
    }
    if (!['GET', 'POST', 'DELETE', 'OPTIONS', 'HEAD'].includes(request.method)) {
      return new Response('Method not allowed', { status: 405 });
    }

    const chunks = [];
    let length = 0;
    if (request.body && request.method !== 'GET' && request.method !== 'HEAD') {
      const reader = request.body.getReader();
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        length += value.length;
        if (length > MAX_BODY) {
          await reader.cancel();
          return new Response('Request too large', { status: 413 });
        }
        chunks.push(value);
      }
    }

    const bytes = new Uint8Array(length);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.length;
    }

    const id = crypto.randomUUID();
    return new Promise((resolve) => {
      const state = { resolve, bridge, method: request.method, controller: null, received: 0, timer: null };
      state.timer = setTimeout(() => this.fail(id, 504), 245000);
      this.pending.set(id, state);
      try {
        bridge.send(
          JSON.stringify({
            type: 'request',
            id,
            method: request.method,
            path: url.pathname + url.search,
            headers: Object.fromEntries(
              REQUEST_HEADERS.filter((key) => request.headers.has(key)).map((key) => [key, request.headers.get(key)]),
            ),
            body: base64(bytes),
          }),
        );
      } catch {
        this.fail(id, 503);
      }
    });
  }

  fail(id, status) {
    const state = this.pending.get(id);
    if (!state) return;
    clearTimeout(state.timer);
    this.pending.delete(id);
    try {
      state.bridge.send(JSON.stringify({ type: 'cancel', id }));
    } catch {}
    if (state.controller) {
      try {
        state.controller.error(new Error('Bridge interrupted'));
      } catch {}
    } else {
      state.resolve(new Response('Local connector unavailable', { status }));
    }
  }

  webSocketMessage(ws, message) {
    if (typeof message !== 'string' || message.length > 2 * MAX_BODY) return;
    let data;
    try {
      data = JSON.parse(message);
    } catch {
      return;
    }
    const state = this.pending.get(data.id);
    if (!state || state.bridge !== ws) return;

    if (data.type === 'headers') {
      if (state.controller) return;
      const headers = new Headers({ 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' });
      for (const key of RESPONSE_HEADERS) {
        if (data.headers?.[key]) headers.set(key, data.headers[key]);
      }
      const noBody = state.method === 'HEAD' || [204, 205, 304].includes(data.status);
      const stream = noBody
        ? null
        : new ReadableStream({
            start: (controller) => {
              state.controller = controller;
            },
            cancel: () => this.fail(data.id, 499),
          });
      state.resolve(new Response(stream, { status: data.status, headers }));
    } else if (data.type === 'chunk') {
      const bytes = decode(data.body);
      state.received += bytes.length;
      if (state.received > MAX_RESPONSE) {
        this.fail(data.id, 502);
        return;
      }
      try {
        state.controller?.enqueue(bytes);
      } catch {
        this.fail(data.id, 502);
      }
    } else if (data.type === 'end') {
      clearTimeout(state.timer);
      this.pending.delete(data.id);
      try {
        state.controller?.close();
      } catch {}
    } else if (data.type === 'error') {
      this.fail(data.id, 502);
    }
  }

  webSocketClose(ws) {
    for (const [id, state] of this.pending) {
      if (state.bridge === ws) this.fail(id, 503);
    }
    try {
      ws.close();
    } catch {}
  }

  webSocketError(ws) {
    this.webSocketClose(ws);
  }
}
