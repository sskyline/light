# Light

Light 常驻 macOS 菜单栏。桌面胶囊显示 Claude Code、Codex 和 Antigravity 的工作状态。点开胶囊可以查看每个会话的工具活动、子代理和自动审批失败原因。

## 使用

从菜单栏打开「连接与诊断」，点击「接入 Hooks」。Light 会备份要修改的配置，并把内置的 `light-hook` 安装到 `~/Library/Application Support/Light/hooks/`。运行时无需 Node.js。

- 同一个工作区可以开多个会话。同一 Agent 有同名会话时，面板会显示短标识。展开会话后，在「…」中可以复制该会话的完整 UUID。
- 点击图钉保留会话。点击箭头可跳回支持的应用或终端。悬停在箭头上可查看目标。
- 要在登录 macOS 后自动启动 Light，请从「应用程序」文件夹打开 Light，在菜单栏勾选「开机启动」。再次点击可关闭。若显示「需系统批准」，点击该项可前往系统设置。

## 开发

Light 用 SwiftUI 绘制界面，用 AppKit 管理浮窗、菜单和鼠标交互。会话状态、跳转与存储的分工见[原生架构说明](docs/architecture.md)。

开发需要 macOS 14 或更新版本及 Xcode Command Line Tools。在仓库根目录运行以下命令。

```sh
make run
```

日常开发使用 `make run`。它会启动 `.build/dev/Light.app`。源码版本、资源和工具链等输入未变时，会复用已有的 Debug 包。修改 Swift 代码后，在终端按 `Ctrl+C`，再运行一次 `make run`，SwiftPM 会增量编译。

| 命令 | 用途 |
| --- | --- |
| `make test` | 运行会话、并发、存储、本地服务、导航及 Hook 命令行测试 |
| `make build` | 打包 `release/macos/Light.app`，内置原生 `light-hook` |
| `make smoke` | 在后台检查应用包、本地服务、只读实例和内置 Hook。不会创建窗口或抢占焦点 |
| `make smoke-ui` | 显式运行可见窗口测试。会置顶、拖动和展开测试胶囊，可能暂时抢占焦点 |
| `make benchmark` | 使用模拟数据测量事件处理、列表构建和标题读取的耗时 |

在 Git 工作区打包后，可以用以下命令核对源码提交。若构建时源码、资源或打包脚本有未提交的改动，提交号后会附加 `-dirty`。

```sh
plutil -extract LightSourceRevision raw release/macos/Light.app/Contents/Info.plist
```

[接入 Hooks](docs/hooks.md) · [文档索引](docs/README.md) · [MIT 许可](LICENSE)
