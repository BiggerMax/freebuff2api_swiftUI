# freebuff2api_swiftUI

原 `freebuff2api` 的 macOS 26+ 原生 SwiftUI 重构版本。

## 当前阶段

这是第一阶段原生骨架，已经包含：

- Swift 6.3 / macOS 26+ SwiftUI 应用；
- 单进程原生 UI 和菜单栏入口；
- 本地 `127.0.0.1:8877` 轻量 HTTP 服务；
- `GET /healthz`；
- `GET /v1/models`、`POST /v1/chat/completions`、`POST /v1/responses`；
- Anthropic `POST /v1/messages` 和 `count_tokens` 适配；
- session → agent-run → SSE 上游链路；
- macOS Keychain 凭据保存；
- `URLSession` 单连接上游客户端；
- 增量 SSE 解码器；
- 有界对话、缓存和日志设计；
- 多账号 token 池：LRU 轮换、session 偏好、429 冷却、失败计数和单账号移除；
- `/healthz` 输出账号总数、可用数和冷却数；
- SwiftUI 账号页与设置页支持逐账号状态、实时冷却倒计时和删除。

OpenAI Chat、Responses 和 Anthropic Messages 已接入统一的 Swift session → agent run → SSE 链路，Responses/Anthropic 流式事件会在本地转换格式；Anthropic 的 `tool_use`、`tool_result`、`tools` 和 `tool_choice` 已转换到上游 OpenAI 工具格式。真实上游请求需要先在设置中保存 authToken，并建议使用本地 `/v1/models` 和测试账号验证。

## 使用 Xcode

直接用 Xcode 打开本目录中的 `Package.swift`，选择 `Freebuff2API` scheme，运行即可。

## 命令行构建和测试

```bash
swift build
swift test
swift run Freebuff2API
```

## 打包 macOS App

生成本地 Release `.app`：

```bash
sh scripts/package-app.sh
open dist/Freebuff2API.app
```

如需使用开发者证书签名：

```bash
CODE_SIGN_IDENTITY="Developer ID Application: 你的名称" sh scripts/package-app.sh
```

## 多 authToken 接入

支持同时配置多个 Freebuff authToken，自动轮换分摊额度：

1. 打开 **设置 → 访问凭据**，在输入框粘贴一个或多个 token（换行或逗号分隔），点击“添加并应用”；
2. 每个账号会以 `abcd••••wxyz` 的脱敏形式列在下方，可单独移除；
3. 也可以点击“导入旧版 JSON 凭据…”合并 `freebuff_credentials.json` 中的全部账号；
4. **账号**页面展示每个账号的实时状态（可用 / 冷却倒计时 / 失败次数 / 上次使用时间），支持一键刷新和移除。

轮换策略：优先复用仍有效的 session；其余账号按“最久未使用”排序，避免单个账号被反复选中；遇到 401 / 403 / 429 或 session 创建失败时自动冷却当前账号并切换到下一个。

所有 token 只写入 macOS Keychain，UI 与日志均不展示完整内容。

## API 暴露与客户端接入

应用默认只暴露本机回环地址：

```text
Base URL: http://127.0.0.1:8877/v1
API Key:  设置页中的本地 API Key
```

启动后可以复制“API 接入”页面中的地址、API Key 和完整示例。

### curl

```bash
curl http://127.0.0.1:8877/v1/models \\
  -H "Authorization: Bearer freebuff-default-key"

curl http://127.0.0.1:8877/v1/chat/completions \\
  -H "Authorization: Bearer freebuff-default-key" \\
  -H "Content-Type: application/json" \\
  -d '{"model":"mimo/mimo-v2.5","messages":[{"role":"user","content":"你好"}]}'
```

### Python OpenAI SDK

```python
from openai import OpenAI

client = OpenAI(
    base_url="http://127.0.0.1:8877/v1",
    api_key="freebuff-default-key",
)

result = client.chat.completions.create(
    model="mimo/mimo-v2.5",
    messages=[{"role": "user", "content": "你好"}],
)
print(result.choices[0].message.content)
```

### Anthropic Messages

```bash
curl http://127.0.0.1:8877/v1/messages \\
  -H "x-api-key: freebuff-default-key" \\
  -H "anthropic-version: 2023-06-01" \\
  -H "Content-Type: application/json" \\
  -d '{"model":"mimo/mimo-v2.5","max_tokens":512,"messages":[{"role":"user","content":"你好"}]}'
```

> 当前服务只监听 `127.0.0.1`，适用于同一台 Mac 上的客户端。不要直接把端口转发到公网；如果需要局域网访问，应先增加鉴权、TLS 和访问控制。

## 公网访问（cloudflared 隧道）

设置页的「公网访问」卡片可以一键开启 cloudflared 快速隧道，让手机或任意设备通过 HTTPS 访问本机 API，无需端口映射：

```text
远程客户端 ──HTTPS──> https://xxx.trycloudflare.com
                             │ 出站 QUIC 连接
                             ▼
               cloudflared 子进程（仅开启时运行）
                             ▼
               127.0.0.1:8877 本地服务（路由零改动）
```

### 快速隧道（随机地址）

1. 打开 **设置 → 访问凭据**，设置一个 ≥16 位的随机 API Key（不要使用默认 key）；
2. 打开 **设置 → 公网访问**：
   - 未安装 cloudflared 时点击「自动安装 (brew)」，或手动执行 `brew install cloudflared`；
   - 点击「开启公网隧道」，等待状态变为 LIVE 并出现 `trycloudflare.com` 地址；
3. 复制公网地址（或扫描界面二维码用手机验证可达性），把 `http://127.0.0.1:8877/v1` 替换为 `https://<地址>/v1` 即可；
4. 用完点击「关闭公网隧道」。

### 固定域名隧道（named tunnel）

随机地址每次重启都会变化。如需固定地址并叠加 Cloudflare Access 登录保护：

1. 在「公网访问」卡片顶部切换到 **固定域名隧道**；
2. 填写隧道名称（如 `freebuff-api`）和固定域名（如 `api.example.com`，**必须已托管在 Cloudflare DNS**）；
3. 首次使用点击「登录 Cloudflare」，在打开的浏览器中完成授权（写入 `~/.cloudflared/cert.pem`）；
4. 点击「开启固定域名隧道」，应用会自动：
   - 创建 named tunnel（幂等，已存在则跳过）；
   - 配置 DNS 解析 `CNAME → <uuid>.cfargotunnel.com`（幂等）；
   - 运行隧道并等待边缘节点 `Registered tunnel connection`；
5. 状态变 LIVE 后展示固定地址；应用会自动检测并提示 **Cloudflare Access 保护状态**（未登录用户返回 302/403 视为已保护；可直接 /healthz 返回 200 视为未保护）。

**开启 Access 登录保护**：浏览器打开「Access 控制台」（应用内一键直达 `one.dash.cloudflare.com`），为固定域名创建 Access Application 并绑定你的登录邮箱/身份提供商，未授权用户将被要求先登录。

> 固定域名长期可达、地址可预测，务必叠加 Access 保护并使用强 API Key；快速隧道地址随机、默认关闭，适合临时使用。

### 安全设计

- 公网模式强制要求强 API Key（≥16 位且非默认），否则拒绝开启；
- 按客户端 IP 限流（默认 120 次/分），超出返回 `429`；
- 公网入口由 cloudflared 提供 TLS，本地仍只监听回环地址；
- 隧道默认关闭、不随应用自启，关闭即终止子进程；
- 应用退出时自动清理 cloudflared 子进程。

## 低内存原则

- 不使用 Electron、Node 子进程或 WKWebView；
- 不使用第三方网络框架；
- 上游请求使用 `URLSession`；
- SSE 按字节增量解析，不聚合完整响应；
- HTTP 服务只监听回环地址（公网访问经 cloudflared 隧道转发，隧道仅在手动开启时运行）；
- UI 使用 `LazyVStack`；
- 对话、缓存和日志均有上限；
- token 只保存于 Keychain；
- 对话文本最多保留 100 条 / 200,000 字符；
- 单条 SSE 行最多 64 KB；
- 单个本地 HTTP 请求最多 1 MB；
- 非流式上游文本最多聚合 1,000,000 字符。
