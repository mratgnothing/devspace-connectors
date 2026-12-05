# ChatGPT 网页端接入 DevSpace（OpenAI Secure MCP Tunnel）

本目录通过 **OpenAI Secure MCP Tunnel** 将本机 `@waishnav/devspace`（端口 `127.0.0.1:7676`）暴露给 ChatGPT。

外层访问控制完全由 OpenAI 隧道负责；本机服务运行在显式的 `tunnel-noauth` 模式下（仅监听 `127.0.0.1`，移除应用层 OAuth 路由并注入进程内随机内部令牌），避免隧道内重复鉴权，同时不修改全局安装的 `@waishnav/devspace` 包。

---

## 架构

```text
ChatGPT 云端
  → OpenAI Secure MCP Tunnel 控制面
  → 本机 tunnel-client (管理页 http://127.0.0.1:8765/ui)
  → http://127.0.0.1:7676/mcp (server.mjs + tunnel-noauth.mjs)
  → 本机 @waishnav/devspace 工作区
```

---

## 部署步骤

### 1. 准备 OpenAI Tunnel 客户端与配置

1. 从 OpenAI 官方渠道获取 `tunnel-client.exe`，放入 `chatgpt-openai-tunnel/bin/tunnel-client.exe`（或在 `settings.json` 中修改 `tunnelClientPath` 指向其实际位置）。
2. 复制隧道配置模板：

```powershell
cd chatgpt-openai-tunnel
Copy-Item profiles\devspace.example.yaml profiles\devspace.yaml
```

3. 编辑 `profiles\devspace.yaml`，将 `tunnel_id` 替换为你自己的 OpenAI Tunnel ID：

```yaml
control_plane:
  base_url: "https://api.openai.com"
  tunnel_id: "tunnel_your_actual_id"
  api_key: "env:CONTROL_PLANE_API_KEY"
```

### 2. 创建本地 `settings.json`

```powershell
Copy-Item settings.example.json settings.json
```

编辑 `settings.json`：

- `allowedRoots`：填入允许 DevSpace 打开的本地项目目录列表。
- `packageRoot`：留空会自动从 `npm root -g` 查找 `@waishnav/devspace`，也可显式填写目录路径。
- `httpProxy`：默认留空（直连）；若网络环境需要 HTTP 代理，填入标准代理地址（如 `http://127.0.0.1:7890`）。

### 3. 配置 Runtime API Key（仅首次）

运行一次密钥配置脚本，或直接运行 `01-start.cmd`（检测到密钥不存在时会自动引导输入）：

```powershell
.\configure-runtime-key.ps1
```

输入的 `CONTROL_PLANE_API_KEY` 会通过当前 Windows 用户的 DPAPI 加密保存到 `runtime\secrets\runtime-key.dpapi`，不以明文落盘。

### 4. 启动服务

双击 `01-start.cmd` 或执行：

```powershell
.\start.ps1
```

启动成功后：

- 本机 DevSpace 监听在 `http://127.0.0.1:7676/mcp`
- OpenAI Tunnel 本地状态页位于 `http://127.0.0.1:8765/ui`

---

## 日常使用与运维

| 脚本 / 快捷文件 | 用途 |
| --- | --- |
| `01-start.cmd` / `start.ps1` | 启动或复用已核验的 DevSpace + OpenAI Tunnel，并自动修复陈旧状态 |
| `02-status.cmd` / `status.ps1` | 检查进程身份核验结果、`7676/healthz`、`8765/readyz` 及隧道模式校验 |
| `03-stop.cmd` / `stop.ps1` | 核验进程身份后安全停止服务并清理状态文件 |

### 正常状态示例

运行 `status.ps1` 后：

- `stateValid`: `true`
- `devspaceHealth`: `200`
- `tunnelReady`: `200`
- `oauthMetadataStatus`: `404`（`tunnel-noauth` 模式下应用层 OAuth 路由已移除）

### 常见问题

- **启动提示端口被未知进程占用**：脚本不会强杀未知进程，请用 `netstat -ano | findstr 7676` 检查占用进程后再重试。
- **隧道未就绪**：查看 `runtime\logs\tunnel-doctor.log` 与 `runtime\logs\tunnel-client.log` 中的诊断信息。
