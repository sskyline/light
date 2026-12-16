# Light 原生架构

Light 有两个可执行程序。菜单栏应用 `Light` 常驻运行，保存会话状态。Agent 触发 Hook 时，`light-hook` 读取一次标准输入，向本机发送事件后退出。两者共用一份事件定义。

## 代码入口

| SwiftPM 目标 | 职责 | 项目内依赖 |
| --- | --- | --- |
| [LightEvents](../Sources/LightEvents) | 定义事件字段、枚举、默认端口和正文上限 | 无 |
| [LightHook](../Sources/LightHook) | 把各 Agent 的输入转换为事件，发送到本地服务 | LightEvents |
| [LightCore](../Sources/LightCore) | 管理会话、存储、导航、Hook 配置和本地服务 | LightEvents |
| [LightApp](../Sources/LightApp) | 用 AppKit 管理窗口与菜单，用 SwiftUI 展示状态和接收操作 | LightCore |
| [LightTests](../tests/LightCoreTests) | 运行回归测试、并发测试和可选的本地性能测试 | LightCore |

依赖关系由 [Package.swift](../Package.swift) 定义。LightCore 内部按职责分目录。只有接入系统的代码需要了解 AppKit、Network 或 SQLite。状态机可用模拟时间单独运行。

## 一条事件如何到达界面

1. [Hook 适配器](../Sources/LightHook/Adapters) 识别 Agent 的原始字段，生成 `RawIncomingEvent`。命令行程序通过 [本机 HTTP 接口](hooks.md) 发送事件。
2. [Transport](../Sources/LightCore/Transport) 拆分请求、校验格式并解码。合法事件进入 `StateStore`。HTTP 响应只说明已经收到事件，过期的轮次不会重新激活会话。
3. [StateStore](../Sources/LightCore/Services/StateStore.swift) 在串行队列上调用 [SessionEngine](../Sources/LightCore/Engine/SessionEngine.swift)。引擎依次处理 Hook、超时、父子关系、审批结果和用户操作，返回发生变化的会话和需要执行的工作。
4. Store 更新超时、跳转目标和固定列表，生成 `AppStateSnapshot`。密集工具事件最多每 750 毫秒触发一次常规刷新。用户输入、错误和完成等重要变化会请求立即刷新。主线程忙时只排队一个快照，交付后再生成最新状态。
5. [SessionList](../Sources/LightCore/Presentation/SessionList.swift) 统一计算可见会话、分组、顺序和胶囊计数。[LightViewModel](../Sources/LightApp/App/LightViewModel.swift) 在主线程管理页面与选中项。计时标签单独订阅时钟，界面没有时间需要更新时停止计时。

## 会话边界

- **会话**按 `agent::完整会话 ID` 区分。共用目录或标题的会话可以独立固定、移除和跳转。同名会话优先显示 UUID 末尾 4 位，碰撞时增加长度，仍无法区分时按完整键排序编号。短标识只用于显示。点击胶囊中的 Agent 时，面板滚动到对应会话。后续事件刷新保留用户的滚动位置。
- **轮次**由用户输入开启。提供 `turnId` 时，每个主会话和子代理分别记录当前轮次及最近 16 个已结束的轮次，用于过滤迟到事件。缺少轮次 ID 的旧 Hook 仍可接入，此时识别乱序事件的能力有限。
- **子代理**由 [Engine](../Sources/LightCore/Engine) 归入根会话。主任务结束时，如仍有子代理在运行，根会话保持活跃。子代理失败会提醒主会话，独立子线程的终端信息不会覆盖主会话的位置。
- **追问**保留各自的事件和操作入口。Antigravity 追问由 [SessionGroup](../Sources/LightCore/Presentation/SessionGroup.swift) 在展示时归组。找不到父会话时，追问仍可单独显示。
- **超时**由单调时钟驱动。每个会话只提交最近的到期时间，所有会话共用一个可重新调度的定时器。事件时间用于历史记录和显示。

## 本地读取和跳转

[SessionCoordinator](../Sources/LightCore/Services/SessionCoordinator.swift) 优先读取父子关系，每批最多 32 条。会话面板打开后才请求标题。读取在后台进行，同批 Codex 查询共享数据库连接与预编译语句。索引和会话文件按文件版本复用。缺失结果按 5 至 60 秒退避重试。

初次分类超过 0.5 秒时，面板先展示可用信息。错误、审批、固定项会优先显示。会话移除后，即使同一个 ID 再次出现，旧查询结果也会被丢弃。

跳转按下列顺序选择目标。

1. 优先使用 Hook 报告并通过校验的 Rex、Ghostty 或 iTerm2 分屏。
2. Claude Code 可以查找唯一匹配的桌面会话。匹配到多个目标时放弃自动定位。
3. 未提供终端位置时，Codex 可用完整 UUID 打开已安装的 Codex 桌面端，Antigravity 可打开应用。缺少可用目标时隐藏箭头。

[SessionNavigator](../Sources/LightCore/Navigation/SessionNavigator.swift) 在后台执行跳转。会话删除或终端切换后，迟到的结果无法更新新位置。成功跳转只确认点击时已显示的审批提醒。

对未接入的客户端（如 Orca），Light 可以根据 Agent Hook 区分多个会话。有完整 UUID 时，可从会话菜单复制。目录、窗口标题和显示顺序都不能可靠定位某个 Chat，因此 Light 不用它们猜测目标。

## 启动、存储和退出

- [AppRuntime](../Sources/LightCore/Services/AppRuntime.swift) 管理目录锁、本地监听、已安装应用检测和 Codex 审批监听。取得目录锁并成功绑定端口后，先恢复固定列表，再开始处理请求。目录或端口被占用时进入只读模式。
- [PinnedSessionRepository](../Sources/LightCore/Infrastructure/PinnedSessionRepository.swift) 保留 v1 格式，默认路径为 `~/Library/Application Support/Light/pinned-sessions.json`。文件可能包含提示词、最近事件和工作目录。新文件权限为 `0600`，在同一目录写完临时文件后原子替换。
- 固定、取消固定及涉及固定项的删除操作在写入成功后才更新界面。文件损坏或版本不兼容时保留原文件，暂停写入并显示提示。退出时先停止接收事件，等待已提交的修改写完，再释放目录锁。
- [StatusMenuController](../Sources/LightApp/App/StatusMenuController.swift) 每次显示菜单时向 macOS 查询登录项状态。开机启动由系统管理，应用不另存开关值。

## 如何扩展

| 需求 | 从哪里改 | 先验证什么 |
| --- | --- | --- |
| Agent 更改了 Hook 字段 | [LightHook/Adapters](../Sources/LightHook/Adapters) 和 [Hook 配置](../Sources/LightCore/Hooks) | 旧输入、新输入、无关事件、用户自定义命令 |
| 新增 Agent | [LightEvents](../Sources/LightEvents)、[Domain](../Sources/LightCore/Domain) 和对应适配器 | 完整 ID、事件顺序、子任务和异常输入 |
| 新客户端提供稳定跳转接口 | [Navigation](../Sources/LightCore/Navigation) 和 [SessionDestinations](../Sources/LightCore/Services/SessionDestinations.swift) | 同目录多会话、目标变化、应用未安装 |
| 调整计数、排序和面板布局 | [Presentation](../Sources/LightCore/Presentation)、[Sessions](../Sources/LightApp/Sessions) 和 [Windows](../Sources/LightApp/Windows) | 折叠、滚动、不同屏幕边缘和减少动态效果 |

## 验证

在项目根目录运行 `make test`。测试使用独立的可执行程序。编译后可按名称前缀单独运行，例如 `.build/debug/LightTests Runtime. Stress. Navigation.`。

`make smoke` 和 `./scripts/smoke.sh` 默认使用后台模式。打包后的 `Light --smoke-test` 直接启动 `AppRuntime`，使用临时目录和随机端口，检查只读实例、本地接口和内置 Hook。两个实例都跳过 `NSApplication`，不会创建胶囊、菜单栏图标或发送鼠标事件。

仅在需要验证实际窗口时运行 `make smoke-ui`（`./scripts/smoke.sh --ui`）。它使用 `Light --smoke-ui`，会把测试胶囊置顶并切换面板，可能抢占焦点。测试覆盖拖动、展开、同名会话、长列表定位、固定和子代理，使用独立剪贴板和模拟登录项。第二个实例仍在后台运行。用 `LIGHT_TEST_ARTIFACTS="$PWD/release/preview" make smoke-ui` 可保留测试窗口截图。

`make benchmark` 用 Release 优化运行模拟数据，分别测量 40 个会话的 10 万条工具事件、500 行列表构建、5,000 条标题索引中的 20 次未命中。后两项报告中位数。首次读取指重新创建索引对象，系统文件缓存可能仍在。测量不包含网络传输和窗口绘制。
