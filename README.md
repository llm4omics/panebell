# PaneBell

**Run multiple CLIs. Know what's done. Know what needs you.**

[![Verify PaneBell](https://github.com/llm4omics/panebell/actions/workflows/ci.yml/badge.svg)](https://github.com/llm4omics/panebell/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: macOS 13+](https://img.shields.io/badge/macOS-13%2B-black.svg)](#requirements)

**[English](README.md) · [简体中文](README.zh-CN.md)**

See which terminal windows have finished a background job or an analysis and which are waiting for your input. Pick a window in your Mac menu bar to jump straight back to it. Save local or remote `tmux` windows as presets to reopen them in the right folder.

PaneBell works with [Codex, Claude Code, AGY and more](docs/setup.md). Other CLIs and scripts can report when they finish or need input with `panebell.py emit`.

**[▶ Watch the 50-second demo](https://llm4omics.github.io/panebell/#video)** · [Try it in your browser](https://llm4omics.github.io/panebell/) · [Download v0.2.0 (source ZIP)](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-source.zip)

[![Save a Paper Planes preset and open the project from the menu bar. Watch the full walkthrough.](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-Preset.gif)](https://llm4omics.github.io/panebell/#video)

In this example, save a **Paper Planes** window, return when Claude Code asks for approval, then reconnect after your Mac wakes up to see all 12 tests pass. [Download the MP4](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-CLI-GitHub.mp4) · [English captions](https://github.com/llm4omics/panebell/releases/download/v0.2.0/PaneBell-CLI-GitHub.en.srt)

<details>
<summary>Explore the menu bar</summary>

```text
  Menu Bar:  [ PB · 2 ]
               ├── ⏳ Waiting / Approval (1)
               │     └── sketchbook · 10 · paper-planes  ──▶ Opens exact tmux pane (Option-click: side-by-side)
               ├── ✓ Unread completions (1)
               │     └── Lantern Atlas                   ──▶ Durable summary; auto-clears if conversation continues
               ├── Pinned / Recently opened
               ├── Live sessions (0ms snapshot + badges) ──▶ Terminal, side-by-side, rename, VS Code, Finder, copy path
               ├── On-demand preset groups + temp tasks  ──▶ GUI preset editor, @preset_id identity, >=20 temp slots
               ├── ─────────────────────────
               ├── Clean idle temporary windows…         ──▶ 4-gate safety check before closing idle shells
               ├── Manage presets… / Edit sessions…
               └── Refresh / Quit PaneBell
```

</details>

## Why PaneBell?

- **Return to the right pane in one click** — Reuses an existing WezTerm tab (via WezTerm CLI IPC, with automatic `Terminal.app` fallback) or creates an on-demand `tmux` window using `@preset_id` identity. **Option-click / Open side by side** attaches an independent grouped `tmux` view (`<session>__mac-…`) so two windows can inspect different panes of the same session without switching each other.
- **Go straight to the tab** — Switching to a verified WezTerm tab or `tmux` split clears its existing reminder and banner. Other splits keep their reminders. Visiting a pane never grants a permission or answers a question.
- **Mark a window’s results as read** — Under **✓ 新完成 · 未读**, expand a window or project group and choose the first item to acknowledge all listed results. This covers every split in the selected window. Other windows, questions, approvals and later arrivals stay unread. You can also use the count button in a result’s details. Return still marks just that one result as read.
- **Live prompts and offline receipts** — PaneBell detects Claude Code permission requests, Codex completions and interactive prompts. You can mark results as read from the menu. When the original conversation continues, the earlier reply reminder clears. Offline acknowledgements sync on reconnect.
- **On-demand window presets & 4-gate idle cleanup** — Includes a built-in macOS GUI preset editor, rename-safe window management, `>=20` temporary task slot isolation, and a 4-gate idle temporary window cleaner (protects presets, active views, multi-pane windows, and any shell with child processes).
- **Zero daemon, zero cloud, zero LLM polling** — Runs natively on macOS (`AppKit` + `UserNotifications`, with optional `terminal-notifier` support) and talks to your local or remote `tmux` host over plain `tmux` and OpenSSH (`ControlMaster`). No required background server process, no open ports, and no model API calls.

## How it works

```mermaid
flowchart LR
    Jobs["tmux Panes (Shell / Claude Code / Codex / Pi)"] -->|"panebell.py emit / hook / signal"| Inbox["SQLite Inbox (events.sqlite3)"]
    Mac["macOS Menu Bar (PaneBell.app)"] <-->|"Local or OpenSSH"| Inbox
    Mac -->|"Open / Focus"| Term["Terminal.app / WezTerm / VS Code"]
    Term <-->|"Independent client view"| Jobs
```

## Try the built-in Mac demo (no setup required)

On a Mac with Xcode Command Line Tools, run the built-in memory-only demo from this directory:

```sh
./demo.sh
```

1. Click **PaneBell Demo · 1 → Waiting for you → Paper Planes** in the macOS menu bar.
2. A small demo window asks permission to check three fictional colours (`teal`, `amber`, `teal`). Click **Allow check**, then close the window.
3. Open **Unread completions** in the menu bar—the result remains unread until you explicitly click **Mark as read**.

The demo runs entirely in memory and touches no server, `tmux` session, model account, or SSH key.

## Requirements

| Machine | Requirements |
|---|---|
| **Mac (menu bar client)** | macOS 13+, Xcode Command Line Tools (`swiftc`), Python 3.9+. Optional: WezTerm, Visual Studio Code |
| **Project host (local Mac or SSH host)** | `tmux`, Python 3.9+, standard OpenSSH key authentication (when remote) |

## 30-second install & automated setup (recommended)

### Option A: Paste into your AI coding agent (Claude Code, Codex CLI, etc.)

Copy and send this prompt to an agent running on your Mac:

> Install and configure PaneBell from `https://github.com/llm4omics/panebell.git` (clone into `~/Applications/panebell-src` if not already in a checkout). Read `README.md` and `docs/setup.md`: if I run `tmux` on a remote SSH host from `~/.ssh/config`, ask me which host alias to use and run `./install.sh --setup --ssh-host <alias>`; otherwise run `./install.sh --setup` for local `tmux`. This builds and self-tests `PaneBell.app`, installs `~/.local/lib/panebell/panebell.py`, scans active `tmux` panes into `~/.config/panebell/config.json` without overwriting existing entries, and losslessly merges Claude Code's observe-only `PermissionRequest` hooks (`~/.claude/settings.json`) and Codex CLI's `notify` callback (`~/.codex/config.toml`, chaining any existing notifier automatically). Finally launch `~/Applications/PaneBell.app` and summarize what was configured.

### Option B: One-line setup wizard

On macOS, open Terminal in the unzipped `PaneBell` folder or a checkout. Pick one command below to build `PaneBell.app`, install the host helper, import active `tmux` directories and merge detected Claude Code and Codex CLI settings. Preview the changes with `python3 ./panebell.py setup --dry-run`.

```sh
# Local Mac tmux workflow:
./install.sh --setup && open "$HOME/Applications/PaneBell.app"

# Or pair with an ~/.ssh/config host alias (deploys helper + merges remote Claude/Codex settings over SSH):
./install.sh --setup --ssh-host studio-box && open "$HOME/Applications/PaneBell.app"
```

macOS may ask permission to display notifications and control `Terminal.app`. Existing `config.json` entries, Claude hooks, and custom Codex `notify` programs are preserved (untouched pre-setup backups are saved in `~/.local/state/panebell/backups/`). Pass `--claude` or `--codex` to pre-create hooks before first launching those tools.

Keep the SSH alias in one place. A sound-only `connection.json` inherits the destination from `config.json`. If the files disagree, PaneBell stops before opening windows or files. See [choosing a host](docs/setup.md#choosing-a-host).

### Manual step-by-step install

1. Build and install only the menu bar app (without scanning `tmux` or touching agent configs):
   ```sh
   ./install.sh
   open "$HOME/Applications/PaneBell.app"
   ```
2. Active `tmux` panes appear immediately under **Live windows**. To edit saved projects manually, click **Open settings…**, edit `~/.config/panebell/config.json` (see [example settings](examples/config.json)), and relaunch PaneBell.
3. Open any entry under **Projects**:
   - Saved projects match their directory (including subdirectories).
   - Live windows follow their exact pane identity even after `cd`.
   - **Pin to menu** keeps frequent projects at the top; **Recently opened** remembers up to eight projects you deliberately opened.

## Send waiting prompts and completion receipts

If you did not run `--setup`, install the helper on your project host. The second command optionally merges Claude and Codex settings on that host.

```sh
./scripts/install-host.sh
python3 ./panebell.py setup --host-only   # optional: losslessly merge Claude Code / Codex configs on a Linux host
```

Inside a `tmux` pane on the host, try the interactive fictional task:

```sh
sh examples/sample-task.sh
```

Select the waiting item in the PaneBell menu to jump to that terminal window and type `y`. The script checks its sample list, reports the duplicate colour, and records a durable completion.

For your own workflows, assign one stable ID per run and emit transitions at real lifecycle points:

```sh
helper="$HOME/.local/lib/panebell/panebell.py"

# When a job needs human input or approval:
python3 "$helper" emit waiting palette-001 --name "Paper Planes" --summary "Check the colour list?"

# After the job has verified its result:
python3 "$helper" emit complete palette-001 --name "Paper Planes" --summary "One duplicate colour."

# If a waiting request is cancelled or handled without a completion receipt:
python3 "$helper" emit clear palette-001 --name "Paper Planes"
```

## Pi on a tmux host

To opt in, run these commands in the PaneBell source directory **on the machine running Pi**.

```sh
./scripts/install-host.sh
python3 "$HOME/.local/lib/panebell/panebell.py" install-pi
```

Start interactive Pi in tmux, or run `/reload` in an idle Pi session. The [Pi extension](host/panebell-pi.js) tracks blocking extension dialogs and reports success or failure once the run settles. Cancelling a run clears its wait. It sends no prompt, tool input or reply text. See [setup and verification](docs/setup.md#pi-extension).

## Claude Code, OpenCode, DSH and T3 Code

After `./scripts/install-host.sh`, run the commands for the tools you use on that machine.

```sh
helper="$HOME/.local/lib/panebell/panebell.py"
python3 "$helper" install-claude
python3 "$helper" install-opencode  # add --legacy for OpenCode 1
python3 "$helper" enable-apps dsh t3code
```

Claude Code and OpenCode report questions, permissions and turn outcomes. For DeepSeek Harness and T3 Code, PaneBell reads local event logs or runtime tables starting at activation. Enable desktop sources separately on the Mac. See the [setup steps and Node requirements](docs/setup.md#agent-and-desktop-notifications).

PaneBell uses silent banners and a menu bar count by default. Long titles and messages scroll together. The controls stay above the Dock and remain visible while you read. Escape keeps the item unread.

## Integrations & configuration

See **[Settings and integrations](docs/setup.md)** for full setup guides:

- **Remote SSH hosts** — Connect over an `~/.ssh/config` host alias with interactive key-unlock retry.
- **WezTerm & deliberate focus tracking** — Use WezTerm as your project terminal and optionally load [`examples/wezterm-focus.lua`](examples/wezterm-focus.lua).
- **Custom launch recipes** — Start specific sessions/directories with a custom command via `~/.config/panebell/recipes.json`.
- **Claude Code** — `./install.sh --setup` can merge the [observer hooks](examples/claude-hooks.json) automatically. Approvals and answers stay in the original tmux session.
- **Codex CLI completion receipts** — Configured automatically by `./install.sh --setup` (chaining any existing notifier via `--forward`), or point `notify` at `codex-notify` manually to capture durable `agent-turn-complete` summaries.

## Verify the local build

From the extracted source directory on macOS:

```sh
./scripts/build.sh
./build/PaneBell.app/Contents/MacOS/PaneBell --self-test
```

PaneBell is distributed as clean, auditable source code and builds an ad hoc signed application locally on your Mac. Released under the [MIT License](LICENSE).
