# Claude 网页端接入 DevSpace

本目录通过 **Cloudflare Worker + SQLite Durable Object（443 WSS 反向中继）** 将本机 `@waishnav/devspace`（端口 `127.0.0.1:7677`）暴露为 Claude 网页端的自定义 MCP 连接器。

---

## 架构

```text
Claude 网页端
  → https://<你的域名或 workers.dev>/mcp
  → Cloudflare Worker + SQLite Durable Object (worker/index.mjs)
  → 已认证的 WebSocket 443 隧道（BRIDGE_TOKEN）
  → 本机桥接客户端 (relay-client.mjs)
  → http://127.0.0.1:7677/mcp（OAuth 2.0 + DCR + Owner Password）
```

- 桥接通道（`BRIDGE_TOKEN`）与 MCP 授权密码（`Owner password`）是两套独立凭据。
- 中继只放行指定的 MCP、OAuth 和健康检查路径，不接受任意目标转发。
- Worker 不落盘任何请求正文或文件内容，默认关闭观测日志。

---

## 部署步骤

### 1. 登录 Cloudflare Wrangler

在仓库根目录执行（首次需要浏览器完成 Cloudflare 授权）：

```powershell
npx wrangler login
```

### 2. 配置 `worker/wrangler.jsonc`

```powershell
cd claude-web
Copy-Item worker\wrangler.example.jsonc worker\wrangler.jsonc
```

- 如果直接使用 Cloudflare 提供的 `*.workers.dev` 域名，保持模板即可。
- 如果你想绑定自己的自定义域名（推荐），取消注释 `worker/wrangler.jsonc` 中的 `routes` 并替换为你的域名与 Zone，同时确保 Cloudflare DNS 中已为该子域名添加记录（例如 `AAAA 100::`，开启 Proxied）。

### 3. 创建本地 `settings.json`

```powershell
Copy-Item settings.example.json settings.json
```

编辑 `settings.json`：

- `publicBaseUrl`：如果你使用自定义域名，填入 `https://claude-devspace.your-domain.com`；如果使用 `workers.dev`，保留占位符，`deploy.ps1` 会自动回填实际部署地址。
- `allowedRoots`：填入允许 Claude 访问的本地工作区目录。
- `requireAdmin`：默认 `false`（普通用户权限运行）；仅当你明确需要本机 `bash` 以管理员权限运行时设为 `true`。
- `httpProxy`：默认留空（直连）；如需通过标准 HTTP 代理连接 Cloudflare，填入代理地址。

### 4. 部署 Cloudflare Worker 并写入桥接密钥

```powershell
.\deploy.ps1
```

该脚本会自动：
1. 生成 32 字节随机 `BRIDGE_TOKEN` 并以 DPAPI 加密保存到 `runtime\private\bridge-token.dpapi`；
2. 调用 Wrangler 部署 `claude-devspace-relay` Worker；
3. 将 `BRIDGE_TOKEN` 写入 Cloudflare Worker Secret；
4. 自动更新 `settings.json` 中的 `bridgeUrl` 并输出公网 `publicMcpUrl`。

### 5. 启动本机服务与桥接客户端

双击 `01-start.cmd` 或运行：

```powershell
.\start.ps1
```

首次启动会自动锁定 `runtime\` 目录 ACL，并生成 DPAPI 加密的 OAuth Owner Password（`runtime\private\owner-token.dpapi`）。

运行 `03-status.cmd` 或 `.\status.ps1`，确认 `localHealthy`、`serverRunning`、`relayRunning`、`bridgeConnected` 均为 `true`。

---

## 在 Claude 网页端完成授权

1. 打开 Claude 网页端 → **Settings → Connectors → Add custom connector**。
2. **Name** 填 `DevSpace`，**Remote MCP server URL** 填你的 `https://<你的域名>/mcp`。
3. 点击 **Continue** / **Connect**；OAuth 客户端保持自动注册（Client ID / Secret 留空）。
4. 跳转到 **Connect DevSpace** 授权页后，确认浏览器地址栏为你的域名。
5. 运行 `02-copy-password.cmd`（或 `.\copy-password.ps1`），将剪贴板中的密码粘贴到 **Owner password** 并点击 **Authorize DevSpace**。密码不会在终端中回显。
6. 回到对话界面启用该连接器，即可让 Claude 直接读写白名单目录并执行命令。

---

## 日常运维

| 文件 | 用途 |
| --- | --- |
| `01-start.cmd` / `start.ps1` | 启动或复用本机 OAuth 服务与 WSS 桥接客户端 |
| `02-copy-password.cmd` / `copy-password.ps1` | 复制 DPAPI 加密保存的 Owner Password 到剪贴板 |
| `03-status.cmd` / `status.ps1` | 检查本机健康状态、进程状态与公网桥接连通性 |
| `04-stop.cmd` / `stop.ps1` | 核验身份后安全停止进程，保留 OAuth 授权数据 |
| `deploy.ps1` | 更新 Worker 代码或重新部署中继 |
