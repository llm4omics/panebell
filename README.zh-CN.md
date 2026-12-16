# PaneBell

**同时运行多个 CLI，随时知道哪些任务已完成，哪些需要你处理。**

[![Verify PaneBell](https://github.com/llm4omics/panebell/actions/workflows/ci.yml/badge.svg)](https://github.com/llm4omics/panebell/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: macOS 13+](https://img.shields.io/badge/macOS-13%2B-black.svg)](README.md#requirements)

**[English](README.md) · [简体中文](README.zh-CN.md)**

哪个窗口的后台任务跑完了？哪项分析出了结果？哪个窗口还在等你确认？PaneBell 会在 Mac 菜单栏提醒你。点选想处理的窗口，就能直接跳回去。还可以把本机或远程的 `tmux` 窗口存成预设，下次打开就进入指定目录。

支持 [Codex、Claude Code、AGY 等工具](docs/setup.md)。其他 CLI 和脚本也可以通过 `panebell.py emit` 在任务完成或需要你操作时发出提醒。

**[▶ 观看 50 秒英文演示](https://llm4omics.github.io/panebell/?lang=zh#video)** · [在线交互体验](https://llm4omics.github.io/panebell/?lang=zh) · [下载 v0.2.0 源码包](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-source.zip)

[![保存 Paper Planes 窗口预设，从菜单栏打开项目。点击观看完整演示。](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-Preset.gif)](https://llm4omics.github.io/panebell/?lang=zh#video)

演示以 **Paper Planes** 为例，先保存窗口预设，再回到原窗口处理 Claude Code 的授权请求。Mac 唤醒重连后，就能看到 12 项测试全部通过。[下载 MP4](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-CLI-GitHub.mp4) · [英文字幕](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-CLI-GitHub.en.srt)

<details>
<summary>查看菜单栏功能</summary>

```text
  菜单栏:  [ PB · 2 ]
             ├── ⏳ 待授权 / 待拍板 (1)   ──▶ 权限确认、提问与满意度调查弹窗，点击直达原窗格（⌥ 并排打开）
             ├── ✓ 新完成 · 未读 (1)      ──▶ 持久化完成摘要，断线可补收，继续对话后自动撤下
             ├── 已固定 / 最近打开        ──▶ 置顶快捷入口与最近主动打开的 8 个项目
             ├── 实时会话与目录菜单       ──▶ 切窗格、重命名、VS Code Remote-SSH、Finder、复制路径
             ├── 按需预设与临时任务       ──▶ 内置 GUI 预设编辑器、@preset_id 防漂移、≥20 临时任务池
             └── 清理空闲临时窗口…        ──▶ 四重安全门禁确认后再回收纯空闲临时 Shell 窗口
```

</details>

## 核心特点

- **一键回到正确窗格，多窗互不抢焦点**：优先通过 WezTerm CLI IPC 精确聚焦已有标签页（自动兜底 `Terminal.app`），按住 `⌥ Option` 或选择并排打开可创建独立分组视图（`<session>__mac-…`），同会话双窗分屏互不干扰。
- **直接进入终端就能消除提醒**。切到 WezTerm 标签页或 `tmux` 分屏时，PaneBell 核对连接和当前窗格，撤下对应的旧提醒和横幅。其他分屏仍保留未读。查看提醒不会替你批准或回答。
- **一键确认同一窗口的完成提醒**。在 **PB → ✓ 新完成 · 未读** 展开窗口或项目组，点击第一项即可确认列出的全部完成提醒。窗口包含它的所有分屏。也可以在任一条详情中点击带条数的按钮，按回车则只确认当前一条。其他窗口、待授权、待回答和新到的提醒都会保留。
- **权限、提问与完成提醒**。结合 Claude Code、Codex 等工具的事件与终端画面检测。已在前台查看的分屏会静默处理等待横幅，停留期间新来的提醒仍计入角标，继续同一对话后会撤下旧回复提醒。
- **按需预设管理与四重门禁临时窗清理**：内置 macOS 原生 GUI「管理按需窗口…」预设编辑器、`@preset_id` 改名不丢身份、窗口重命名与四重安全门禁空闲临时窗口清理（自动保护预设窗口、活跃视图、多窗格和含子进程窗口）。
- **零常驻服务端、零云账号、零模型轮询**：原生 `AppKit` + `UserNotifications`（可选 `terminal-notifier`），直接复用系统 OpenSSH（`ControlMaster`）与 `tmux`，支持本机 Mac 或远程 SSH 主机开箱即用，不开放端口，不消耗模型 Token。

## 在 Mac 上体验内置演示（免配置）

在装有 Xcode Command Line Tools 的 Mac 上直接运行：

```sh
./demo.sh
```

点击菜单栏 **PaneBell Demo · 1 → Waiting for you → Paper Planes**，在弹出的演示窗口点击 **Allow check** 并关闭窗口，再打开 **Unread completions** 查看持久化未读结果。演示完全在内存中运行，不需要远程主机、`tmux` 会话、SSH 密钥或模型账号。

## 30 秒安装与自动配置（推荐）

**环境要求**：Mac 端需 macOS 13+、Xcode Command Line Tools 与 Python 3.9+（可选 WezTerm、VS Code）；项目所在机器（本机或远程 Linux/macOS）需 `tmux` 与 Python 3.9+。

### 方式一：发给你的 AI 编程助手自动完成（Claude Code / Codex 等）

把下面这段引导词直接复制发给正在 Mac 上运行的终端 Agent：

> 请帮我安装并配置 PaneBell（仓库：`https://github.com/llm4omics/panebell.git`，若当前不在仓库目录请先克隆到 `~/Applications/panebell-src`）。先阅读 `README.zh-CN.md` 与 `docs/setup.md`：若我通过 `~/.ssh/config` 连接远程 SSH 主机跑 `tmux`，请先确认主机别名并运行 `./install.sh --setup --ssh-host <别名>`；若仅在本机使用 `tmux`，直接运行 `./install.sh --setup`。该命令会自动编译自检 `PaneBell.app`、安装 `~/.local/lib/panebell/panebell.py`、扫描当前活跃 `tmux` 会话生成或补充 `~/.config/panebell/config.json`（保留已有配置），并无损合并 Claude Code 的 `PermissionRequest` 观察钩子（`~/.claude/settings.json`）与 Codex CLI 的 `notify` 完成回调（`~/.codex/config.toml`，已有通知器会自动串联保留）。最后启动 `~/Applications/PaneBell.app` 并汇报配置摘要。

### 方式二：命令行一键向导

在 Mac 的终端中进入解压后的 `PaneBell` 文件夹或克隆的仓库根目录。根据使用场景任选下方一条命令，编译应用、安装助手、导入活跃的 `tmux` 目录，并合并检测到的 Claude Code 和 Codex CLI 设置。可先用 `python3 ./panebell.py setup --dry-run` 预览变更。

```sh
# 仅在本机 Mac 运行 tmux：
./install.sh --setup && open "$HOME/Applications/PaneBell.app"

# 或配对远程 SSH 主机别名（对应 ~/.ssh/config 中的 Host 别名，如 studio-box）：
./install.sh --setup --ssh-host studio-box && open "$HOME/Applications/PaneBell.app"
```

向导会自动跳过裸 `$HOME` 与根目录窗格、保留已有项目配置，并在 `~/.local/state/panebell/backups/` 保存修改前的原始配置备份（未检测到 `~/.claude` 或 `~/.codex` 时默认跳过，可追加 `--claude` / `--codex` 显式写入）。

建议仅在 `~/.config/panebell/config.json` 设置 `sshHost`。只在 `connection.json` 开启提示音时，窗口、终端和文件操作仍沿用该主机。若两处指定不同目标（包括一处显式留空），请统一设置后重新启动。详见[主机选择](docs/setup.md#choosing-a-host)。

### 分步手工安装与自定义事件上报

1. **仅编译安装菜单栏应用（不自动扫描或改写 Agent 配置）**：
   ```sh
   ./install.sh
   open "$HOME/Applications/PaneBell.app"
   ```
   首次安装会生成空的个人配置 `~/.config/panebell/config.json`（留在仓库之外，参考 [虚构配置示例](examples/config.json)）。已有窗格会立即显示在 **Live windows**；也可点击菜单 **Open settings…** 手动维护项目列表。
2. **单独在项目主机安装助手并发送自定义事件**：
   ```sh
   ./scripts/install-host.sh
   python3 ./panebell.py setup --host-only   # 可选：仅在远程主机无损合并 Claude Code / Codex 配置
   sh examples/sample-task.sh                # 在 tmux 窗格中试跑交互式虚构示例
   ```
   在自有脚本或工作流中，为每次运行分配稳定 ID 即可上报状态流转：
   ```sh
   helper="$HOME/.local/lib/panebell/panebell.py"
   python3 "$helper" emit waiting palette-001 --name "Paper Planes" --summary "Check the colour list?"
   python3 "$helper" emit complete palette-001 --name "Paper Planes" --summary "One duplicate colour."
   ```

## Pi 交互提醒

在运行 Pi 的主机上，从 PaneBell 源码目录执行以下命令。

```sh
./scripts/install-host.sh
python3 "$HOME/.local/lib/panebell/panebell.py" install-pi
```

在 tmux 中打开 Pi，已有的空闲会话可输入 `/reload`。扩展会提醒你处理 Pi 扩展的确认框和问题，在重试及排队请求结束后通知成功或失败。取消运行会清除等待状态。扩展只报告状态与定位信息，不传送对话或命令正文。详见[接入与验证](docs/setup.md#pi-extension)。

## Claude Code、OpenCode、DSH 与 T3 Code

在运行工具的机器上执行 `./scripts/install-host.sh`，再按需运行对应命令。

```sh
helper="$HOME/.local/lib/panebell/panebell.py"
python3 "$helper" install-claude
python3 "$helper" install-opencode  # OpenCode 1 需加 --legacy
python3 "$helper" enable-apps dsh t3code
```

Claude Code 和 OpenCode 会报告提问、待授权、完成与失败。遇到需要决定的操作，回到原会话处理。DeepSeek Harness 和 T3 Code 从启用时开始只读本机记录。使用 Mac 桌面版时，也在 Mac 执行下方命令。可只写其中一个工具名。需要支持 SQLite 和 Zstandard 的 Node.js 22.15 或更高版本。

```sh
python3 "$HOME/Applications/PaneBell.app/Contents/Resources/panebell.py" enable-apps dsh t3code
```

默认使用静音横幅和菜单栏 PB 角标。点击提醒后，长标题和正文可以滚动、选取和复制，底部按钮始终留在屏幕可用区域内。按 Esc 或关闭窗口保留未读，按回车标为已读。详见[接入与验证](docs/setup.md#agent-and-desktop-notifications)。

## 进阶配置与本地验证

- **详细集成指南**：远程 SSH 主机配置、WezTerm 焦点记录（[`examples/wezterm-focus.lua`](examples/wezterm-focus.lua)）、自定义启动命令 `recipes.json`、Codex 完成通知及 Claude Code 自动权限提醒（[`examples/claude-hooks.json`](examples/claude-hooks.json)），详见 **[配置与集成说明（英文）](docs/setup.md)**。
- **本地构建与自检**：运行 `./scripts/build.sh && ./build/PaneBell.app/Contents/MacOS/PaneBell --self-test`。本版本以纯源码方式分发，在本机编译并完成 ad hoc 签名。遵循 [MIT 许可证](LICENSE)。
