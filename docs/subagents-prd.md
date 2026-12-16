# PRD · 子 Agent 并发聚合与父子会话管理

> 本文保留最初的设计和验收场景。当前代码路径、职责划分和验证方法见[原生架构说明](architecture.md)。

| 项目 | 内容 |
|---|---|
| 目标分支 | `feat/macos-native-swift`（原生 Swift 架构） |
| 文档状态 | 已实现 |
| 更新日期 | 2026-12-02 |
| 核心覆盖 | Claude Code（Agent / Workflow 并发）、Codex（多代理子线程）、Antigravity（追问分组边界对齐） |
| 核心原则 | 一眼可见、安静常驻、聚合优先、异常穿透 |

---

## 1. 背景与问题

Light 的定位是“不抢焦点的桌面状态胶囊”，回答用户几个高频问题：AI 还在工作吗？有没有卡在自动审批失败或出错？当前最需要关注哪条任务？

随着 **Claude Code（`Agent` / `Workflow` 多代理并发）** 与 **Codex（多代理子线程）** 成为高频日常用法，一个主任务下经常会同时拉起 3～15 个甚至更多子 Agent。当前实现暴露出四个核心问题：

1. **Claude Code 子代理事件污染主会话**
   `HookInstaller` 尚未接入 `SubagentStart` / `SubagentStop`，`light-hook` 也未解析 `agent_id` / `agent_type`。子代理上报的工具调用共享主会话 `session_id`，直接覆盖主会话 `currentTool`，并迅速冲刷掉 `recent` 的 30 条事件缓存。
2. **Codex 多代理子线程造成顶层会话爆炸**
   Codex 派发的子代理拥有独立 `thread_id`，会作为一堆平级顶层会话涌入胶囊和面板，导致胶囊计数膨胀（如 `Codex ×7`），结束后又在「空闲」分组留下一片一次性子线程；`StateStore` 目前还保留着“主会话轮次结束后丢弃工具事件”的临时绕过逻辑。
3. **主任务状态与计时失真**
   主会话本体 `Stop` 但后台子代理仍在运行时，胶囊会过早显示“完成”并回到空闲；或者主会话在等待一个长耗时子代理期间，因主线程超过 4 分钟无直接事件而被工作看门狗误收敛为 `idle`。
4. **父子对话概念边界尚未统一**
   近期已为 Antigravity 落地了基于 `SessionGroup` 的「追问 / 引用追问」分组。随着子 Agent 越来越多，需要明确划分**人发起的分支追问**与**Agent 派发的并发子代理**在数据模型、计数和展示上的边界。

---

## 2. 产品目标与非目标

### 2.1 目标

- **胶囊零膨胀**：无论一个主任务下拉起多少个子代理或追问，胶囊只按**根主会话**计数。
- **状态准确连贯**：只要主会话本体或任一归属子代理仍在运行，主会话在胶囊和面板中统一表现为**「工作中」**，计时不断裂；等整棵任务树真正结束再转入 `done -> idle`。
- **异常必穿透**：任意子代理触发 `auto_approval_failed` 或 `error`，必须第一时间冒泡到主会话与胶囊（含未读琥珀点/错误提示），不因聚合折叠而被埋没。
- **面板克制聚合**：在展开面板中，子代理以**默认折叠的聚合条目**呈现，高并发（10+）场景下不撑爆高度、不污染主会话 `recent` 事件流、不进入「空闲」分组。
- **边界清晰可扩展**：保持 Antigravity「追问 / 引用追问」与「执行型子代理」的语义隔离，为后续接入更多多代理工具预留统一事件协议。

### 2.2 非目标

- 不为子代理提供完整对话输出、完整历史时间线或独立终端复刻。
- 不支持单独固定（Pin）子代理，也不为子代理提供独立的终端恢复（Resume）入口。
- 不在胶囊上新增“主会话暂停 / 仅子代理运行”的独立状态词或子代理数字徽章（后台子代理跑着时直接显示「工作中」）。
- 不在面板中渲染多层嵌套树（多级子代理统一压平聚合至根主会话）。

---

## 3. 核心概念划分：追问 vs 子代理

按**发起方与用户使用方式**，将所有父子会话关系划分为两类：

- **追问 / 分支对话（Follow-up）**：**人**主动发起的分支讨论（如 Antigravity 的引用追问 / 追问）。数量通常较少（1～3 条），每条有用户关心的独立标题与上下文，后续可能回看或移除。
- **子代理（Subagent）**：**主 Agent** 自动派发的并发执行单元（如 Claude Code 的 `Agent` / `Workflow`、Codex 的 `thread_spawn` 子线程）。数量可高达十几个，短命、一次性，用户主要关心“还有几个在跑、谁出错了、总体跑完没有”。

| 维度 | 追问（现有 `SessionGroup`） | 子代理（新增聚合层） |
|---|---|---|
| 典型来源 | Antigravity 追问 / 引用追问 | Claude Code Agent/Workflow、Codex 多代理子线程 |
| 胶囊计数 | 归入主会话，算 1 个 | 归入主会话，算 1 个 |
| 状态冒泡 | 子追问运行/报错时，主行显示 `追问 · 工作中` / 报错 | 任一子代理运行/报错时，主行直接显示 `工作中` / 报错 |
| 面板展示 | 展开主会话后显示独立缩进子行（可见各自标题） | 展开主会话后显示**默认折叠**的聚合条目（`子代理 · ... ▸`） |
| 独立操作 | 保留独立展开、移除、跳转 | 无独立 Pin / 跳转 / 独立空闲行 |
| 空闲与清理 | 随 `SessionGroup` 进空闲组，1 小时自动回收 | **不进空闲组、不持久化**；主会话新一轮提问时自动清理已完成项 |
| 数据载体 | 独立 `SessionState`，由 `SessionGroup` 归组 | 挂在主会话 `SessionState.subagents` 中的轻量状态 |

> **追问过多时的收口约定**：当前 1～3 条追问保持全部缩进展示不变；当同一主会话下累积的**空闲历史追问 > 3 条**时，默认只露出“活动中的追问 + 最近 2 条空闲追问”，其余旧追问折为一行 `还有 N 条历史追问 ▸`。
>
> **前瞻预留**：若未来 Antigravity 也在 `conversation_parents` 中写入非人发起的后台子代理，可在元数据层按关系类型（`followUp` / `subagent`）直接分流到对应模型。

---

## 4. 核心用户场景

- **场景 A：Claude Code 并发调研 / Workflow 编排**
  主会话同时拉起 6 个子 Agent（如 `Explore`、`code-review` 等）。胶囊仍显示 `Claude 工作中 · 1m12s`（不显示 `×7`）。展开面板后，主会话行提示 `工作中（6 子代理）`，进展时间线中有一条默认折叠的 `子代理 · 6 运行中 ▸`；点击后可扫一眼每个子代理正在执行的动作和用时。
- **场景 B：Codex 多代理子线程**
  Codex 主线程通过 `thread_spawn` 派发 3 个子线程并行改代码与跑测试。子线程不再作为独立会话散落在面板和空闲列表里，而是自动归并到主线程的「子代理」聚合条目中。
- **场景 C：主会话先停、后台子代理继续运行**
  Claude Code 主会话收到 `Stop`，但仍有 2 个后台子代理未结束。胶囊与主会话行继续保持「工作中」且计时不归零；待最后 1 个子代理也收到 `SubagentStop` 后，主会话进入「刚完成」（8 秒后回空闲）。
- **场景 D：子代理触发自动审批失败或报错**
  6 个并发子代理中有 1 个触发 `PermissionDenied`（或 Codex guardian 拒绝/超时）。主会话立刻记入 `unreadApprovals`，胶囊亮起琥珀点并切换为「自动审批失败」；展开面板后，该失败事件既出现在主会话进展的未读提醒中，也在「子代理」聚合条目里高亮置顶展示子代理名称与失败原因。
- **场景 E：用户发起新一轮提问**
  主会话收到新的 `user_prompt`：上一轮已完成的子代理记录自动清空；若上一轮仍有后台子代理还在运行，则保留在当前列表中继续跟踪。
- **场景 F：Light 晚启动或父子关系晚落库**
  - Light 在子代理启动后才打开，只收到子代理事件但内存里没有父会话：只要能拿到 `parentSessionId`（UUID），自动建立对应父会话壳并挂载子代理，同时按现有逻辑异步补全父会话标题与跳转目标。
  - Codex 子线程第一个事件到达时 `state_5.sqlite` 尚未写入或尚未查完：采用短延迟本地查询 + 晚绑定合流，查到父线程后无缝并入父会话的 `subagents`，不留残余顶层会话。

---

## 5. 交互与视觉规范

### 5.1 悬浮胶囊

- 胶囊计数与展示逻辑保持极简：只统计非空闲的**根主会话**。
- 后台仅有子代理在跑时，胶囊状态直接为「工作中 · 用时」，不引入新文案、不增加子代理角标。
- 任意子代理处于 `error` 或 `auto_approval_failed` 时，胶囊边框颜色、状态文案与未读琥珀点与主会话自身异常表现完全一致。

### 5.2 展开面板 · 主会话行

- 状态优先级不变：`error > auto_approval_failed > (working / waiting) > done > idle`。
- 当主会话处于 `working` / `waiting` 且存在运行中的子代理时，状态行附带轻量数量提示：
  - 示例：`Claude Code · 工作中（3 子代理）· 1m 20s`
  - 若当前无运行中子代理（仅有已完成子代理），恢复普通展示：`Claude Code · 工作中 · 1m 35s`（或展开时显示主会话 `currentToolAction`）。
- 若有未读的自动审批失败（无论来自主会话还是子代理），主会话行保留现有琥珀未读圆点。

### 5.3 展开面板 · 「子代理」聚合条目（进展时间线内）

在 `TaskProgressView` 中，当主会话当前轮次存在任意子代理记录（运行中、异常或已完成）时，展示一条与「工具活动」平级的聚合条目 **「子代理」**：

1. **默认状态：折叠**
   单行摘要根据子代理状态组合展示：
   - 存在异常：`子代理 · 1 异常，2 运行中 ▸`（带琥珀/红强调色）
   - 仅有运行中：`子代理 · 3 运行中 ▸`
   - 运行中 + 已完成：`子代理 · 2 运行中，4 已完成 ▸`
   - 全部已完成：`子代理 · 已完成 6 个 ▸`
2. **展开后：紧凑子任务列表**
   - **排序规则**：异常（`error` / `auto_approval_failed`） > 运行中（`working` / `waiting`） > 已完成（`done`）。同状态内按最近活跃时间倒序。
   - **单行格式**（无独立 Pin、无独立跳转按钮）：
     - 运行中：`[角色/名称] · [当前工具动作，缺省为“工作中”] · [运行时长]`
       例：`Explore · 搜索文件 · 18s`、`reviewer · 运行测试 · 42s`
     - 异常：角色/名称高亮（琥珀/红），右侧显示状态词（`自动审批失败` / `出错`）与时间；下方紧跟 1～2 行原因摘要，点击可展开全文（未读审批按会话批量确认：展开该会话、跳转回该会话、收到新一轮人类提问或点击异常详情时自动清空未读）。
     - 已完成：`[角色/名称] · 已完成 · [总耗时]`（弱化灰字）。
   - **已完成数量保护（防 10+ 并发炸版）**：
     - 已完成 ≤ 3 条：直接展示紧凑单行。
     - 已完成 > 3 条：默认折叠为一条次级汇总行 `已完成 N 个子代理 ▸`，点击后再展开全部已完成项。
3. **「清空进展」行为**
   用户点击面板右上角「清空进展」时，清空历史事件、未读审批提醒及已结束的子代理记录；仍在运行中的子代理保留。

---

## 6. 状态机、数据模型与本地协议

### 6.1 本地事件协议扩展（`POST /event`，向后兼容）

现有字段保持不变，新增以下可选字段与事件类型：

- **新增 `EventType`**：
  - `subagent_start`：子代理启动
  - `subagent_stop`：子代理正常结束
- **`RawIncomingEvent` 新增可选字段**：
  - `parentSessionId: String?`：归属的主会话 ID（当子代理自身使用独立 `sessionId` 时提供，如 Codex 子线程）
  - `subagentId: String?`：子代理唯一标识（如 Claude 的 `agent_id`，或 Codex 的子 `thread_id`）
  - `subagentName: String?`：子代理展示名/角色（截断上限 60 字，如 `Explore`、`code-review`、`agent_nickname` / `agent_role`）

> 兼容规则：未携带 `subagentId` 且非 `subagent_*` 类型的旧事件，行为与当前版本 100% 一致。

### 6.2 `SubagentState` 与 `SessionState` 数据模型

在 `LightCore/Models.swift` 中新增轻量结构体 `SubagentState` 并挂载到 `SessionState`：

```swift
public struct SubagentState: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String               // subagentId（归属主会话内唯一）
    public var name: String?            // 展示名（如 Explore / 角色名 / 昵称）
    public var status: AgentStatus      // working / waiting / autoApprovalFailed / done / error
    public var currentTool: String?     // 经 ToolActivity 归约或原始工具名
    public var currentAction: String?   // 一句话动作摘要（如“读取 StateStore.swift”）
    public var message: String?         // 异常/审批失败原因或结束摘要
    public var startedAt: String
    public var lastEventAt: String
    public var endedAt: String?
}
```

- `SessionState` 新增 `public var subagents: [SubagentState]?`（为空时省略，保持快照整洁）。
- 每个主会话内存中的 `subagents` 设上限（如 50 条）：超出时优先保留运行中与异常项，按 `endedAt` 淘汰最早完成的记录。
- **不持久化**：`pinned-sessions.json` 不保存 `subagents`，重启后仅恢复主会话固定态。

### 6.3 事件归流与主会话状态聚合规则（下沉至 `StateStore`）

1. **事件隔离**
   - 当事件携带 `subagentId`（或类型为 `subagent_start` / `subagent_stop`）时，路由到目标主会话（`parentSessionId ?? sessionId`）下对应的 `SubagentState`。
   - 子代理的 `tool_use` / `tool_result` / `approval_request` / `subagent_start` / `subagent_stop` **只更新 `SubagentState`**，**不写入**主会话 `recent`（防止冲爆 30 条上限），也**不覆盖**主会话 `currentTool` 和 `lastPrompt`。
   - 子代理的 `auto_approval_failed` 与 `error` **既更新 `SubagentState`**，也**写入主会话 `recent`（`auto_approval_failed` 同时记入 `unreadApprovals`）**，消息自动附加前缀（如 `[Explore] ...`），保证异常可追溯、可已读确认。
2. **主会话有效状态聚合**
   `StoredSession` 内部区分主会话本体状态（`mainStatus`、`mainTurnEnd`）与子代理集合，对外输出聚合后的 `SessionState.status`：
   - 令 `activeSubagents = subagents.filter { $0.status == .working || $0.status == .waiting }`。
   - **主会话 `stop` 但 `activeSubagents` 非空**：记录 `mainStatus = .done`（及 `mainTurnEnd`），但对外 `status` 保持 `.working`，**保留 `startedAt` 不清空**，暂不启动 8 秒 `done` 收敛计时器。
   - **最后一个 `activeSubagent` 结束**：若 `mainStatus == .done`（或主会话本来就已 `idle`），此时对外转入 `.done` 并启动 8 秒收敛至 `.idle`；若 `mainStatus == .working`，主会话继续保持 `.working`。
   - **子代理触发 `error` / `auto_approval_failed`**：
     - `auto_approval_failed`：对外立即提升为 `.autoApprovalFailed`（60 秒无新事件后回落：若主会话或其余子代理仍在运行则回落为 `.working`，否则回落为 `.idle`）。
     - `error`：对外立即提升为 `.error`（5 秒 linger 后回落：若主会话或其余子代理仍在运行则回落为 `.working`，否则回落为 `.idle`）。
   - **主会话 `user_prompt`**：清空上一轮 `status == .done` 或已结束的 `error` 子代理；仍在 `working / waiting` 的后台子代理保留。
   - **主会话 `interrupt`**：主会话立刻转 `.idle`，同时将未结束的运行中子代理收敛为已中断/移除，避免界面残留假活跃状态（若后台子代理后续确有新事件上报，可重新激活）。
   - **主会话 `session_end`**：主会话按现有规则删除/保留（固定或有未读审批时转 `idle`），同时清理其全部运行中子代理与计时器。
3. **双层超时看门狗**
   - **主会话保活**：任一子代理收到活动事件时，同步刷新主会话 `lastEventAt` 并重置主会话的 4 分钟 `staleWorkingSeconds` 看门狗，防止主会话在等待长耗时子代理时提前转 `idle`。
   - **子代理独立看门狗**：每个运行中子代理独立维护 4 分钟无事件超时（`waiting` 为 60 秒）。超时后该子代理自动收敛为 `.done`（标记 `endedAt`），并重新评估主会话聚合状态——确保子代理异常崩溃漏发 `SubagentStop` 时不会把主会话永久锁死在「工作中」。

---

## 7. 各 Agent 接入与父子识别方案

### 7.1 Claude Code

1. **Hook 安装器（`HookInstaller.swift`）**
   在 `claudeSpecs` 中新增两项（升级时自动补齐缺失项并备份配置）：
   - `SubagentStart` -> `subagent_start`
   - `SubagentStop` -> `subagent_stop`
2. **原生适配器（`Sources/LightHook/main.swift`）**
   - `runClaude` 新增合法类型 `subagent_start`、`subagent_stop`（及 PascalCase 映射）。
   - 解析 stdin JSON 中的 `agent_id` -> `subagentId`、`agent_type`（或子代理名称字段）-> `subagentName`。
   - 对 `PreToolUse` / `PostToolUse` / `PermissionRequest` / `PermissionDenied`：若 stdin 包含非空 `agent_id`，同样附带 `subagentId` 与 `subagentName` 上报。
3. **实现前实测校验项**
   - 确认本机 Claude Code 在 `Agent` 工具并发与 `Workflow` 场景下，各 Hook 事件实际传入的字段名（`agent_id`、`agent_type`、`session_id` 是否始终为主会话 UUID、后台子代理的 `PermissionDenied` 是否带 `agent_id`）。

### 7.2 Codex CLI / Desktop

1. **Hook 层（`HookInstaller.swift` + `Sources/LightHook/main.swift`）**
   - 保持现有 6 个官方 Hook，检查新版 Codex CLI 是否在 payload 中透传父线程/子代理字段（以及 `SubagentStart` / `SubagentStop` 支持情况），有则直接填入 `parentSessionId` / `subagentId` / `subagentName`。
2. **本地元数据解析（`SessionLookups.swift` 扩展）**
   已确认本机 `~/.codex/state_5.sqlite` 的 `threads` 表包含完整子线程元数据：
   - `source`（JSON）：`{"subagent":{"thread_spawn":{"parent_thread_id":"<uuid>","depth":1,"agent_path":"...","agent_nickname":"...","agent_role":"..."}}}`，以及非派生内部子代理形态 `{"subagent":{"other":...}}`。
   - 表列：`agent_nickname`、`agent_role`、`agent_path`、`attached_thread_parent_id`。
   - 新增 `CodexThreadHierarchy` 查询：
     - 读取指定 `thread_id` 的 `source`、`attached_thread_parent_id`、`agent_nickname`、`agent_role`。
     - 若存在 `parent_thread_id`（或 `attached_thread_parent_id`），沿父链递归向上解析至**根主线程 UUID**（带环保护与最大深度限制，统一压平 `depth > 1` 的孙子线程）。
     - 展示名优先级：`agent_nickname`（如非空）或 `agent_role`（如 `explorer` / `worker`）或 `agent_path` 末段。
     - 对于无 `parent_thread_id` 的内部系统子代理（如 `source` 为 `{"subagent":{"other":...}}`），在实现前确认实际触发场景，默认过滤不暴露为顶层脏会话。
3. **晚绑定与合流机制（`StateStore`）**
   - 当一个新的 Codex `thread_id` 首次上报事件且 payload 未自带 `parentSessionId` 时：
     - 同步/快速异步查询一次 `CodexThreadHierarchy`（可沿用 Antigravity 的“首次本地查询完成前暂缓独立露出”思路，避免子线程在胶囊/面板短暂闪烁 1 秒又消失）。
     - 若查到根父线程：立刻将该线程的已有状态/事件合并迁移进根父会话的 `subagents[thread_id]`，并删除临时顶层条目；后续同一 `thread_id` 的事件命中内存映射表 `childToRoot[thread_id]` 直接直通路由，不再重复查库。
     - 若根父会话尚未在内存中：以根父线程 UUID 自动创建父会话壳并触发标题与桌面跳转查询。
   - **清理旧补丁**：待父子线程合流稳定后，移除/收窄 `StateStore.swift` 第 238 行“Codex 主会话 `turnEnd != nil` 时丢弃工具事件”的临时绕过逻辑。
   - **自动审批拒绝关联（`CodexReviewWatcher`）**：若 `guardian_review_feedback` 记录在子 `thread_id` 上，需同步跟踪活跃子线程并将拒绝事件路由回根父会话的 `subagents` 与 `unreadApprovals`。

### 7.3 Antigravity

- 保持现有 `SessionGroup` 追问 / 引用追问逻辑不变。
- `AntigravityConversationInfo` 保留扩展位，便于未来区分人发起的追问与自动子代理。

---

## 8. 边界情况与容错设计

| 边界场景 | 处理策略 |
|---|---|
| Light 晚启动，先收到子代理事件、内存中无父会话 | 若有 `parentSessionId`（或 Claude 共享 `session_id`），直接创建父会话壳并挂载该子代理，异步拉取父会话标题与跳转目标 |
| 乱序事件（`subagent_stop` 后又迟到一条 `tool_result`） | 若子代理刚在极短时间内结束（如 2 秒内），忽略迟到的 `tool_result`，避免死而复生；若是新的 `subagent_start` 则允许重新进入运行态 |
| 子代理异常崩溃，漏发 `subagent_stop` | 单子代理 4 分钟无事件看门狗自动收敛为结束，触发主会话重新评估状态，防止永久卡在「工作中」 |
| 15～30 个子代理并发高频上报 | 子代理工具事件只做 O(1) 字典更新，沿用 `StateStore` 0.75s 发布节流，防止 SwiftUI 频繁全量重排；`subagents` 上限 50 条 |
| 多级嵌套子代理（`depth >= 2`） | 沿父链追溯到根主会话并压平展示，不做多层树缩进 |
| 未知/系统内部子线程（如 Codex `subagent.other` 或 app 建议请求） | 延续现有 `ignoreCodexSuggestionTurn` 思路过滤非用户任务，不污染面板与胶囊 |
| 只读模式（端口/数据目录已被另一实例占用） | 与现有只读模式一致，禁止写盘与状态修改操作 |

---

## 9. 分阶段实施计划

### Phase 1 · 协议与核心聚合引擎（`LightCore`）
- 扩展 `Models.swift`（`EventType`、`RawIncomingEvent`、`SubagentState`、`SessionState.subagents`）。
- 在 `LocalHTTPServer` 解析新增协议字段（向后兼容旧 payload）。
- 在 `StateStore` 实现子代理路由、主会话聚合状态机、双层超时看门狗、晚绑定合流接口（`reparentSession` / 路由缓存）。
- 补齐 `LightCoreTests` 单元测试（覆盖并发聚合、主停子跑、异常穿透与回落、新一轮清理、子代理超时防锁死、晚绑定迁移）。

### Phase 2 · Claude Code 接入（`LightHook` + `HookInstaller`）
- 实测验证本机 Claude Code `Agent` / `Workflow` Hook payload 字段。
- `HookInstaller` 增加 `SubagentStart` / `SubagentStop` 规格与升级检测。
- `light-hook claude` 支持子代理事件与 `agent_id` / `agent_type` 透传。
- 更新 `HTTPAndHookTests` 覆盖 Claude 子代理端到端上报。

### Phase 3 · Codex 多代理子线程接入（`SessionLookups` + `LightViewModel`）
- 在 `SessionLookups` 实现 `CodexThreadHierarchy`（读取 `state_5.sqlite` 的 `source`、`attached_thread_parent_id`、`agent_nickname`、`agent_role` 并解析至根线程）。
- 在 `LightViewModel` / `StateStore` 接入 Codex 子线程首查缓显与晚绑定合流，扩展 `CodexReviewWatcher` 跟踪活跃子线程审批拒绝。
- 评估并清理 `StateStore` 现有 Codex 子工具丢弃补丁。
- 补齐 SQLite 单元测试。

### Phase 4 · 面板 UI 与冒烟验证（`LightApp` + `scripts/smoke.sh`）
- 主会话状态副文本增加运行中子代理数量轻提示（如 `工作中（3 子代理）`）。
- 在 `TaskProgressView` 实现默认折叠的「子代理」聚合条目、紧凑展开列表、异常置顶与已完成 > 3 条二次折叠。
- 补齐 Antigravity 空闲历史追问 > 3 条收口保护。
- 扩展 `scripts/smoke.sh` 端到端冒烟验证与 UI 回归检查，并同步更新 `docs/hooks.md` 与 `docs/roadmap.md`。

---

## 10. 验收标准

1. **胶囊计数**：主会话并发拉起 8 个 Claude Code 子代理或 5 个 Codex 子线程时，胶囊中该 Agent 仍计为 **1 条**活动会话，不出现 `×9` / `×6`。
2. **后台保活**：主会话发送 `stop` 但仍有子代理处于 `working` 时，胶囊与主会话行保持「工作中」且用时连续；最后一个子代理 `subagent_stop` 后，主会话进入「刚完成」并在 8 秒后回空闲。
3. **长任务防误收敛**：主会话静默等待子代理超过 4 分钟期间，只要子代理持续上报工具事件，主会话不误转 `idle`；若子代理静默超时 4 分钟，子代理自动收敛且主会话随之正常结束。
4. **异常穿透**：任意子代理发生 `auto_approval_failed` 或 `error` 时，胶囊立即显示对应异常状态与未读琥珀点；展开后在主会话进展与「子代理」条目中均能直接看到子代理名称和原因；异常超时回落后若仍有其他子代理在跑，恢复为「工作中」。
5. **事件与列表隔离**：子代理高频调用 50 次工具后，主会话 `recent` 仍完整保留主会话的提问与里程碑；子代理结束后不出现在「空闲」分组，也不写入 `pinned-sessions.json`。
6. **面板紧凑度**：展开主会话时「子代理」条目**默认折叠**；手动展开后，运行中与异常置顶，已完成超过 3 条自动折成汇总行；主会话发起新一轮 `user_prompt` 后，上一轮已完成子代理自动清空。
7. **追问不回归**：Antigravity 的「追问 / 引用追问」保持 `SessionGroup` 独立子行体验不变，所有既有 `make test` 与 `make smoke` 用例全部通过。
