# DevSpace Connectors

一套将本地 [`@waishnav/devspace`](https://www.npmjs.com/package/@waishnav/devspace) MCP 工作区同时接入 **ChatGPT 网页端**、**Claude 网页端** 与 **Gemini 网页端** 的独立多端连接器集合。

三个连接器在本地端口、运行态目录、OAuth 数据库与公网入口上彼此完全隔离，可按需单独启用，也可同时运行。

---

## 为什么用 DevSpace？

相比通过 Remote Control 远程控制本机的 **Codex**、**Claude Code** 或 **Antigravity**（往往容易断连、连接不稳定、响应慢，手机端操作体验也不够顺手），通过 **DevSpace** 直接在官方网页端 / 手机端接入本机工作区有两个核心价值：

1. **手机与网页端便捷、稳定直连本机**：打开 ChatGPT、Claude 或 Gemini 的网页端 / 手机 App 就能直接查看和修改本机代码、运行命令，无需远程桌面或维护脆弱的 Remote Control 会话。
2. **最大化利用订阅额度（相当于“白嫖”额外额度）**：
   - **ChatGPT** 与 **Gemini** 的网页端额度与桌面 Agent 额度**独立计算**，用网页端连本机等于把闲置的网页端额度直接变成可用的本地编程额度；
   - **Claude** 网页端通过精简 MCP 工具调用本机，相比桌面端 Agent 的上下文与消耗速率通常更低，同样任务更省额度。

---

## DevSpace 能做什么？

**DevSpace** 是一个运行在你本机的 MCP（Model Context Protocol）服务端。通过本仓库提供的安全隧道或中继层，网页端 / 手机端 AI 可以直接操作你授权的本机工作区，核心能力包括：

| MCP 工具 | 能力说明 | 典型使用场景 |
| --- | --- | --- |
| `open_workspace` | 打开白名单内的本地项目目录 | 让 AI 浏览目录结构、定位模块与入口文件 |
| `read` | 读取工作区内的文件内容 | 检查源码、配置文件、测试脚本、构建日志 |
| `write` | 创建新文件或写入内容 | 生成新模块、脚手架、文档或配置 |
| `edit` | 对已有文件做精准局部修改 | 修 Bug、重构函数、调整配置，无需整文件覆盖 |
| `bash` | 在本机通过 Git Bash 执行命令 | 运行单元测试、构建项目、查看 `git diff` / `git status`、执行脚本 |

这意味着你可以直接在 **ChatGPT / Claude / Gemini 网页端** 里完成“看代码 → 改代码 → 跑测试 → 看报错 → 再修复”的完整闭环，同时把代码和密钥留在本地电脑，不必把私有仓库上传到第三方平台。

---

## 三端架构与对比

| 连接器目录 | 目标网页端 | 本机监听端口 | 公网传输方式 | 鉴权模型 |
| --- | --- | --- | --- | --- |
| [`chatgpt-openai-tunnel/`](./chatgpt-openai-tunnel/) | ChatGPT | `127.0.0.1:7676` | OpenAI Secure MCP Tunnel (`tunnel-client`) | 外层由 OpenAI 隧道鉴权，本机运行 `tunnel-noauth` 模式（强制仅监听 `127.0.0.1`） |
| [`claude-web/`](./claude-web/) | Claude Web | `127.0.0.1:7677` | Cloudflare Worker + SQLite Durable Object（443 WSS 反向中继） | OAuth 2.0 + 动态客户端注册（DCR）+ Owner Password（DPAPI 加密） |
| [`gemini-web/`](./gemini-web/) | Gemini Web | `127.0.0.1:7678` | Cloudflare Worker + SQLite Durable Object（443 WSS 反向中继） | OAuth 2.0 + DCR + **Gemini 兼容层**（CORS、路径归一化、`client_secret_basic`、`resource`/`scope` 规范化） |

### 为什么 Claude / Gemini 端采用 Cloudflare Worker 443 WebSocket 中继？

- **端口友好**：全程走标准 HTTPS / WSS 443 出站连接，无需开放本机公网端口，也避免部分网络环境对 `cloudflared` 7844 端口的重置问题。
- **免费额度可用**：基于 Cloudflare Workers + SQLite Durable Object，个人使用在 Workers Free 计划内即可运行。
- **零持久化日志**：Worker 代码不向 Durable Object 存储写入任何请求体或文件内容，默认关闭 Cloudflare Worker `observability` 日志。

---

## 安全模型与边界说明

1. **仅回环监听**：三个本地服务均强制绑定 `127.0.0.1`，拒绝监听 `0.0.0.0` 或公网接口。
2. **目录白名单（`allowedRoots`）**：文件工具仅允许打开你在 `settings.json` 中显式列出的本地目录。
3. **本机凭据加密**：OAuth Owner Password、Cloudflare 桥接令牌（`BRIDGE_TOKEN`）以及 OpenAI `CONTROL_PLANE_API_KEY` 均通过 Windows DPAPI 绑定当前用户加密保存，不以明文落盘。
4. **运行目录 ACL 锁定**：`claude-web` 与 `gemini-web` 首次启动时会自动通过 `icacls` 将运行态目录权限收紧为仅当前 Windows 账户与 `SYSTEM` 可访问。
5. **进程身份核验**：启动与停止脚本均会核验可执行文件路径与命令行参数；若目标端口被未知进程占用，会直接报错停止而不会误杀其它程序。
6. **命令执行边界提醒**：`bash` 工具以当前 Windows 账户权限在 Git Bash 中执行命令。`allowedRoots` 是文件工具的白名单，**不是操作系统级沙箱**；请在 AI 客户端中开启工具调用审批（确认后再执行敏感命令）。

---

## 环境准备（通用）

- **操作系统**：Windows 10 / 11（PowerShell 5.1+）
- **Node.js**：`>= 20.12`（需在 `PATH` 中，或在各连接器 `settings.json` 中填写 `nodePath`）
- **Git for Windows**：用于提供 `bash` 工具所需的 Git Bash（默认从 `PATH` 查找，也可在 `settings.json` 指定 `gitBinDir`）
- **Cloudflare 账号**（仅 `claude-web` / `gemini-web` 需要）：用于部署中继 Worker

### 1. 克隆仓库并安装依赖

```powershell
git clone https://github.com/mratgnothing/devspace-connectors.git
cd devspace-connectors
npm install
```

根目录 `npm install` 会安装 `undici`（供本机 WSS 桥接客户端使用）与 `wrangler`（供 Cloudflare Worker 部署使用）。

### 2. 安装 DevSpace 核心包

```powershell
npm install -g @waishnav/devspace
```

启动脚本会自动通过 `npm root -g` 定位 `@waishnav/devspace`；如果你将其安装在了自定义路径，可在对应连接器的 `settings.json` 中填写 `packageRoot`。

### 3. 可选：出站 HTTP 代理

默认情况下，所有连接器均**直连**公网（不依赖任何第三方代理客户端）。

如果你的网络环境需要通过标准 HTTP/HTTPS 代理访问 OpenAI 或 Cloudflare，只需任选一种标准方式配置即可：

- 在对应连接器的 `settings.json` 中填写 `"httpProxy": "http://127.0.0.1:7890"`（替换为你的代理地址）；或
- 在终端环境变量中设置 `HTTPS_PROXY` / `HTTP_PROXY` / `DEVSPACE_HTTP_PROXY`。

留空时自动使用直连。

---

## 分端部署与使用指南

请按你要接入的平台，进入对应目录查看详细步骤：

1. **ChatGPT 网页端**：阅读 [`chatgpt-openai-tunnel/README.md`](./chatgpt-openai-tunnel/README.md)
2. **Claude 网页端**：阅读 [`claude-web/README.md`](./claude-web/README.md)
3. **Gemini 网页端**：阅读 [`gemini-web/README.md`](./gemini-web/README.md)

---

## 仓库结构

```text
devspace-connectors/
├── README.md                        # 总览文档（本文件）
├── package.json                     # 公共依赖（undici / wrangler）
├── shared/
│   └── proxy-helper.mjs             # 标准可选 HTTP 代理读取器（默认直连）
├── chatgpt-openai-tunnel/           # ChatGPT 端：OpenAI Secure MCP Tunnel + tunnel-noauth
├── claude-web/                      # Claude 网页端：Cloudflare Worker 中继 + OAuth
└── gemini-web/                      # Gemini 网页端：Cloudflare Worker 中继 + Gemini OAuth 兼容层
```

## 开源许可

[MIT License](./LICENSE)
