# Gemini 网页端接入 DevSpace

本目录通过 **Cloudflare Worker + SQLite Durable Object（443 WSS 反向中继）** 与内置 **Gemini OAuth 兼容层**，将本机 `@waishnav/devspace`（端口 `127.0.0.1:7678`）暴露为 Gemini 网页端的自定义 MCP 连接器。

---

## 架构与 Gemini 兼容层说明

```text
Gemini 网页端
  → https://<你的域名或 workers.dev>/mcp
  → Cloudflare Worker + SQLite Durable Object (worker/index.mjs)
  → 已认证的 WebSocket 443 隧道（BRIDGE_TOKEN）
  → 本机桥接客户端 (relay-client.mjs)
  → http://127.0.0.1:7678/mcp（server.mjs Gemini 兼容层 + @waishnav/devspace）
```

### 为什么需要 `server.mjs` 中的 Gemini 兼容层？

Gemini 网页端在对接自定义 MCP OAuth 服务器时，存在若干与默认 MCP OAuth 实现的细微差异。`gemini-web/server.mjs` 在不修改 `@waishnav/devspace` 源码的前提下，通过外层 Express 包装完成了兼容处理：

1. **CORS 与预检请求**：返回浏览器/云端 MCP 客户端所需的 `Access-Control-*` 响应头并处理 `OPTIONS` 预检。
2. **元数据路径归一化**：将 `/mcp/`、`/.well-known/oauth-protected-resource`、`/.well-known/openid-configuration` 等变体路径统一路由到标准端点。
3. **动态客户端注册（DCR）增强**：在元数据中声明支持 `client_secret_basic`，并在 `/register` 省略 `token_endpoint_auth_method` 时默认补齐，同时强制非回环 `redirect_uri` 使用 HTTPS。
4. **`resource` 与 `scope` 规范化**：在 `/authorize` 与 `/token` 请求中自动补齐或规范化尾部斜杠与缺省 `scope`。
5. **HTTP Basic Auth 转换**：在 `/token` 与 `/revoke` 端点将 `Authorization: Basic ...` 客户端凭据透明转换为表单字段供下游校验。
6. **最小化脱敏日志**：仅记录方法、路径、状态码与错误码，绝不打印查询参数、令牌、密码或正文。

---

## 部署步骤

### 1. 登录 Cloudflare Wrangler

```powershell
npx wrangler login
```

### 2. 配置 `worker/wrangler.jsonc`

```powershell
cd gemini-web
Copy-Item worker\wrangler.example.jsonc worker\wrangler.jsonc
```

如需绑定自定义域名，取消注释 `routes` 并替换为你的域名与 Zone（同时在 Cloudflare DNS 添加对应记录，如 `AAAA 100::` 且开启 Proxied）；否则可直接使用 `*.workers.dev`。

### 3. 创建本地 `settings.json`

```powershell
Copy-Item settings.example.json settings.json
```

编辑 `settings.json`：

- `publicBaseUrl`：自定义域名地址（使用 `workers.dev` 时保持模板占位符即可，部署时会自动回填）。
- `oauthAllowedRedirectHosts`：模板已预置 Google / Gemini 官方 OAuth 回调域名白名单，一般无需改动。
- `allowedRoots`：填入允许 Gemini 访问的本地工作区目录。
- `httpProxy`：默认留空（直连）；如需通过标准 HTTP 代理连接 Cloudflare，填入代理地址。

### 4. 部署 Cloudflare Worker 并写入桥接密钥

```powershell
.\deploy.ps1
```

### 5. 启动本机服务与桥接客户端

双击 `01-start.cmd` 或运行：

```powershell
.\start.ps1
```

运行 `03-status.cmd` 或 `.\status.ps1`，确认 `localHealthy`、`serverRunning`、`relayRunning`、`bridgeConnected` 均为 `true`。

---

## 在 Gemini 网页端完成授权

1. 打开 Gemini 网页端：`https://gemini.google.com/customize/connectors`（**Personal Intelligence → Connectors → + Custom**）。
2. 在 **Connect to an MCP server** 弹窗中填入你的 `https://<你的域名>/mcp`。
3. 展开 **Additional settings**，**Client ID** 与 **Client secret 保持留空**（由 Gemini 通过 RFC 7591 动态客户端注册自动完成），点击 **Next**。
4. 跳转到 **Connect DevSpace** 授权页后，确认地址栏为你的域名。
5. 运行 `02-copy-password.cmd`（或 `.\copy-password.ps1`），将密码粘贴到 **Owner password** 并点击 **Authorize DevSpace**。
6. 授权完成后返回 Gemini 对话界面，启用该连接器即可使用。

---

## 日常运维

| 文件 | 用途 |
| --- | --- |
| `01-start.cmd` / `start.ps1` | 启动或复用本机 Gemini DevSpace OAuth 服务与 WSS 桥接客户端 |
| `02-copy-password.cmd` / `copy-password.ps1` | 复制 DPAPI 加密保存的 Owner Password 到剪贴板 |
| `03-status.cmd` / `status.ps1` | 检查本机健康状态、进程状态与公网桥接连通性 |
| `04-stop.cmd` / `stop.ps1` | 核验身份后安全停止进程，保留 OAuth 授权数据 |
| `deploy.ps1` | 更新 Worker 代码或重新部署中继 |
