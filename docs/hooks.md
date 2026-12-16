# Hook 接入与排障

启动 Light，从菜单栏打开「连接与诊断」，点击「接入 Hooks」。安装器会把内置的 `light-hook` 复制到 `~/Library/Application Support/Light/hooks/light-hook`，补齐缺失事件并更新 Light 生成的命令。现有配置在修改前会备份，用户自定义的处理器会保留。若检测到其他程序同时改动了配置，请刷新后重试。

在项目根目录执行 `make build` 后，也可以用命令行安装和检查。

```sh
./release/macos/Light.app/Contents/MacOS/Light --install-hooks
./release/macos/Light.app/Contents/MacOS/Light --check-hooks
```

| Agent | 默认目标文件 | 原生 Hook 命令形态 |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` | `"$HOME/Library/Application Support/Light/hooks/light-hook" 'claude' '<event>'` |
| Codex | `~/.codex/hooks.json` | `"$HOME/Library/Application Support/Light/hooks/light-hook" 'codex' '<event>'` |
| Antigravity | `~/.gemini/config/hooks.json` | `"$HOME/Library/Application Support/Light/hooks/light-hook" 'antigravity' '<event>'` |

## 验证

在仓库根目录运行以下命令。健康检查应返回 `ok: true`，发送测试提示后胶囊会显示 Claude 工作中。最后一条命令结束测试会话。

```sh
curl -fsS http://127.0.0.1:51789/health
printf '%s' '{"session_id":"hook-check","prompt":"检查 Hook 接入"}' | ./release/macos/Light.app/Contents/MacOS/light-hook claude user_prompt
curl -fsS http://127.0.0.1:51789/state
printf '%s' '{"session_id":"hook-check"}' | ./release/macos/Light.app/Contents/MacOS/light-hook claude session_end
```

如果使用自定义端口，应用和 Hook 进程需要使用相同的 `LIGHT_PORT`。应用支持通过 `CLAUDE_CONFIG_DIR` 和 `CODEX_HOME` 指定配置目录。

三个适配器的日志位于系统临时目录，文件名分别是 `light-hook.log`、`light-codex-hook.log` 和 `light-antigravity-hook.log`。日志仅记录时间、事件类型和发送结果，或记录该事件已忽略。日志不保存提示词、工具参数和工作目录。

## 本机事件接口

Light 默认监听 `127.0.0.1:51789`。每个连接处理一次请求，超时为 5 秒。服务仅接受本机 Host，拒绝带 `Origin` 的请求。接口没有用户身份验证，请勿将端口转发到网络。

| 请求 | 说明 |
| --- | --- |
| `GET /health` | 查询服务状态和协议版本 |
| `GET /state` | 查询会话快照。响应可能包含提示词和工具摘要，请勿直接公开。只在本地读取的标题和分组信息不随响应发送 |
| `POST /event` | 发送一条 `application/json` 事件。正文上限为 32 KiB |

命令行程序负责转换 Agent 的原始输入。直接调用 HTTP 接口时请用 [RawIncomingEvent](../Sources/LightEvents/RawIncomingEvent.swift) 的字段名。

```json
{
  "agent": "codex",
  "type": "user_prompt",
  "sessionId": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
  "turnId": "11111111-2222-3333-4444-555555555555",
  "message": "检查会话分组"
}
```

- `agent` 和 `type` 必填，合法值见[事件枚举](../Sources/LightEvents/EventTypes.swift)。`sessionId` 请使用完整 ID。缺失时，同一个 Agent 的事件会归入默认会话。
- `turnId` 可选。同一轮的事件使用同一 ID，可防止上一轮的延迟事件干扰当前任务。合法的旧事件仍会收到 HTTP 200。
- 普通进展事件省略 `terminal` 时保留上次的终端位置。显式传入 `null` 时清除位置。终端对象包含 `kind` 和 `id`，Rex 还可提供 `session`。
- JSON 及字段类型错误返回 HTTP 400，正文超限返回 413，媒体类型不匹配返回 415。

## 子 Agent 聚合说明

- **Claude Code**：执行「接入 Hooks」时会自动注册 `SubagentStart` 和 `SubagentStop` 事件；`light-hook` 会同步提取 `agent_id` 与 `agent_type`，将后台子代理聚合并展示在主会话任务进展的「子代理」折叠行中（默认折叠），不再污染主会话最近工具轨迹。
- **Codex**：自动读取 `~/.codex/state_5.sqlite` 的 `threads` 表（`source` JSON 中的 `subagent.thread_spawn` 与 `attached_thread_parent_id`），将多代理子线程归并到根会话名下，不增加胶囊并发计数。

