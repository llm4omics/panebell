# Settings and integrations

The Mac reads `~/.config/panebell/config.json` when the app starts. A project has a display name, a tmux session name and an absolute or home-relative directory on the project host. Directory names may contain spaces. A missing directory produces an error. The private configuration is outside the checkout. [Fictional configuration](../examples/config.json)

## Choosing a host

Keep the destination in `~/.config/panebell/config.json` or in `~/Library/Application Support/PaneBell/connection.json`. Status requests, terminal actions, project shortcuts and the file browser use the same destination. Both files accept `sshHost` and `ssh_host`.

- An omitted host inherits the other file's setting. With neither set, PaneBell uses the local Mac.
- An empty string explicitly selects the Mac. If multiple values are present they must agree, including within one file. Fix conflicting settings before installing or opening a project.
- To change hosts with setup, keep the destination only in `config.json`. Use `python3 ./panebell.py setup --ssh-host studio-box` for SSH or `python3 ./panebell.py setup --ssh-host ''` for local tmux. Relaunch after a change.
- To validate the destination without connecting or writing files, run `python3 ./panebell.py setup --check-connection`. Keep your settings and the output of `panebell.py connection` private.

A sound-only profile can contain just `{"notification_sound": true}`. The menu and its helpers also search `/opt/homebrew/bin` and `/usr/local/bin` after the existing PATH entries.

## Automated non-destructive setup (`--setup`)

Run `./install.sh --setup` on the Mac (or `python3 ./panebell.py setup` anytime after installation) to configure PaneBell in one step without overwriting existing preferences:

```sh
# Preview planned changes without modifying any file:
python3 ./panebell.py setup --dry-run

# Local Mac setup (builds app, installs helper, imports active tmux directories, merges detected Claude/Codex configs):
./install.sh --setup

# Pair with a remote SSH host alias from ~/.ssh/config (deploys helper + merges remote Claude/Codex configs over SSH):
./install.sh --setup --ssh-host studio-box

# Configure only a Linux/SSH tmux host directly on that machine:
./scripts/install-host.sh && python3 ./panebell.py setup --host-only
```

How `panebell.py setup` behaves:
- **Active `tmux` discovery**: Skips grouped views containing `__mac` or beginning with `pb-view-`, ignores bare `$HOME` and `/`, preserves every existing entry in `~/.config/panebell/config.json`, and appends newly discovered `(session, path)` pairs.
- **Claude Code hooks (`~/.claude/settings.json`)** — When setup detects `~/.claude` or `claude`, it adds the [observer hooks](../examples/claude-hooks.json) for interactive sessions, questions, approvals and turn outcomes. It keeps existing matchers and hooks. Use `--claude` to force discovery or `--no-claude` to skip it.
- **Codex CLI callback (`~/.codex/config.toml`)**: When `~/.codex` (or `$CODEX_HOME`) or `codex` is detected (or `--codex` is passed; `--no-codex` skips), inserts a top-level `notify` array before the first `[table]` header. If a custom top-level `notify` array already exists, PaneBell wraps it via `codex-notify --forward '<json-argv>'` so your original notifier continues receiving every turn notification alongside PaneBell.
- **Idempotency & backups**: Re-running `setup` produces zero duplicate entries. Before modifying an existing configuration file for the first time, `setup` saves an untouched copy in `~/.local/state/panebell/backups/`. This includes `config.json.bak` when the original project list is empty. Later runs retain the first backup. Pass `--json` for machine-readable output.

## Remote project host

1. Configure an SSH alias in your own SSH config. Check it with `ssh studio-box true`, replacing the fictional alias. Set up key authentication on the Mac.
2. On the host, install tmux and Python 3.9+ and run `./scripts/install-host.sh` from a checkout. Alternatively copy only `panebell.py` to `~/.local/lib/panebell/panebell.py`. To install elsewhere, set `remoteHelper` in the Mac settings to the absolute path of the helper on the host. SSH must be able to find `python3` and that account’s tmux server.
3. Set `"sshHost": "studio-box"` on the Mac and relaunch. For local operation, follow [Choosing a host](#choosing-a-host). SSH transports both the status requests and the interactive terminal. On a failed project-open connection, **Log in and retry** opens a terminal where you can unlock your key. The pending project is retried after a successful login.

To use WezTerm for projects, set `"terminal": "wezterm"`. The default is `"terminal"`. SSH unlock uses Terminal.app. VS Code remote opening requires the Remote - SSH extension and an absolute remote path. Finder opens local paths.

## Launch something other than a shell

The host account can define `~/.config/panebell/recipes.json`. An entry applies when creating a new window at the matching session and directory. Existing windows continue their original jobs. Supply executable arguments as strings.

```json
[
  {
    "session": "sketchbook",
    "path": "~/Sandbox/paper-planes",
    "command": ["python3", "-i"]
  }
]
```

## Connect an AI or batch runner

The `emit` CLI accepts `waiting`, `clear` and `complete`. Use a distinct run ID for every new job. Call it inside the job's tmux pane to capture its identity. A noninteractive runner can pass `--session` and `--path` to offer a project link. Without either, the event still has a readable summary. An event requesting permission takes you to the runner. Grant or deny the request in that runner.

Codex CLI users can opt into durable turn-completion receipts through its external notification command. Point `notify` in your own Codex configuration at Python and the installed helper followed by `codex-notify`. Supply the actual absolute helper path since an argument array does not expand shell variables. Load the configuration in a new Codex session running inside tmux. The adapter consumes an explicit `agent-turn-complete` notification and deduplicates by thread and turn ID. It does not infer an approval request from reply text. Call `emit waiting` from an appropriate approval hook if you want waiting events as well. If your setup already defines a notification program, have that program forward the same event to PaneBell.

## Pi extension

Use the Pi coding agent in an interactive tmux pane. The optional extension uses the [Pi extension API](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/extensions.md) and has been tested with Pi 1.9.1. A standard PaneBell setup leaves Pi unchanged. To opt in, run the following from a source checkout on the project host.

```sh
./scripts/install-host.sh
helper="$HOME/.local/lib/panebell/panebell.py"
python3 "$helper" install-pi --dry-run
python3 "$helper" install-pi
```

The installer links the bundled adapter into `~/.pi/agent/extensions/panebell-pi.js`. It honors `PI_CODING_AGENT_DIR` and refuses to overwrite another extension. Use `/reload` in an idle Pi session, or start Pi normally inside tmux. Check `python3 "$helper" signals` for a `pi` row with a live pane. The Mac pairing check reports how many Pi panes have no event connection. To disable the integration, move the PaneBell link out of the extensions directory and reload Pi.

- `ui_prompt_start` and `ui_prompt_end` bracket blocking extension dialogs. Approval decisions stay in Pi. A sentence ending in a question mark, a shell password prompt or a custom screen without these events has no guaranteed Pi notification.
- `agent_before_settle` supplies the outcome. Only `agent_settled` announces the final result after automatic work finishes. Cancellation produces no success alert. A later turn clears an older unread result from the same session.
- The adapter runs only in interactive TUI mode. Print, JSON, RPC, and sessions with extension loading disabled are outside this integration. The status record contains an opaque session fingerprint, a random event ID, state, timestamp, process and tmux identity. It excludes prompts, replies, command arguments and error text.

### Adding another interactive agent

Run `panebell.py signal <agent> <session-id> <state> <event-id>` as a direct child of the interactive process, in its original tmux environment. Use an opaque session ID and a distinct, stable ID per state transition. Retry with the same ID. Send `ready` on attachment, `working` on new work, `permission` or `question` while blocked, and `working` or `idle` on resolution. Use `done` or `error` only for a final result, `idle` for cancellation and `closed` on shutdown. A closed pane loses its jump target while its most recent completion remains available. The client consumes the latest state per session, up to 128 recent sessions. A prompt already resolved between snapshots needs no action and may never appear.

## Host JSON protocol v1

Use the installed helper on the host. Each invocation of `serve` reads one UTF-8 JSON object from standard input and returns one object. Check the exit status before parsing. Calls without a version retain their existing response shape. Explicit requests must use the integer `1`. Probe capabilities before using optional features.

```sh
helper="$HOME/.local/lib/panebell/panebell.py"
printf '%s\n' '{"protocol_version":1,"action":"describe"}' | python3 "$helper" serve
printf '%s\n' '{"protocol_version":1,"action":"console_snapshot"}' | python3 "$helper" serve
printf '%s\n' '{"protocol_version":1,"action":"receipts","after":0,"limit":64}' | python3 "$helper" serve
```

- `describe` lists actions and features without opening an inbox. Versioned `console_snapshot` reports `pane_sample` and `process_sample`. Treat a failed or partial sample as uncertain. Join linked panes by `key` and `pane_lstart`. The foreground identity uses `fg_pid`, `fg_lstart` and `exec_comm`. Wait hints inferred from the current screen carry `confidence="inferred"`. The versioned pane rows omit screen text. Pass a `since_activity` object mapping raw keys to the last valid `activity_token`. An unchanged token allows the client to retain its prior screen observation for the same instance.
- In a foreground Codex pane, `waiting_input` with `wait_kind="prompt"` means the visible editor appears ready. Editing can remain possible during generation. The helper also checks progress controls, prompts and the location of the cursor across wrapped status lines. When it cannot establish a turn state, it reports `unknown`. A visible editor never generates or clears a completion receipt.
- `receipts` returns a separate, append-only history of explicit outcomes. Record each page and its `next_after` cursor atomically. Request the next page with the same `db_epoch` and that cursor in `after` while `has_more` is true. Limits range from 1 to 256. A change of epoch or a cursor beyond the end requires a fresh replay from zero. Hold the old history and surface any gap. `history_complete=false` means an older writer may have left unobservable transitions. Never infer absence from a corrupt page. Fetching history leaves the original unread inbox unchanged.
- IDs are SHA-256 hex digests of compact ASCII JSON arrays using Python `json.dumps(values, separators=(",", ":"), ensure_ascii=True)`. Hash `["emit", id]` for an explicit event and `["agent_signal", agent, sid, event]` for a signal with the public session fingerprint. The receipt omits command and message bodies. Keep event IDs stable across retries.
- On supported builds a local PTY can run `python3 "$helper" host-attach demoabcd sketchbook '42:%1:88' --active-pane --plain`. Replace the fictional arguments with a client ID, exact session and live pane key. Negotiate both `host-attach.active-pane` and `host-attach.plain`. The optional plain mode passes prefix keys through and hides the status line only in the private view. Detaching retires the view and leaves the source session running. Shared focus remains the behavior of the original call. Support is conservatively limited to known [tmux versions with the client flag](https://github.com/tmux/tmux/blob/master/CHANGES).
- If `describe` also offers `host-attach.hyperlinks` and your terminal supports OSC 8, append `--hyperlinks` to `--active-pane --plain`. This advertises hyperlink support for that one client. It does not enable generic passthrough, modify server options or open anything. Receiving terminals must treat the target as untrusted even if the label looks familiar. Clients without the feature should omit the flag.

#### Opening more than one window in a session

When `describe` advertises `open.named-window`, an explicit v1 `open` may supply both `window_name` and a fresh random `window_token` of 32 lowercase hexadecimal digits. The following example opens an interactive shell in an existing directory. It creates the session if necessary, leaves other clients on their selected windows, and ignores command recipes.

```json
{"protocol_version":1,"action":"open","session":"sketchbook","path":"~/Sandbox/origami","client":"demoabcd","window_name":"Review","window_token":"373b92ef84ab4ea585932fbdad7d0a5b"}
```

The name can contain 1–80 letters, digits, interior spaces and `_.+(),[]=-`. Do not include `choice` or `exact`. Different tokens can create separate windows with the same name and directory. A live token belongs to one pane and appears only on that pane in v1 `console_snapshot`. Treat this as correlation data, never authorization. After an interrupted call, match exactly one token, session, path and instance before binding. A missing or duplicated marker is inconclusive. Do not repeat a create after losing the reply. Older helpers can ignore optional fields, so always negotiate the feature first.

Plain isolated attachments link only the requested window. Its closure ends the view. The private terminal title can report a ` grid=COLSxROWS` suffix for clipping unused cells, or ` gone` when the target pane disappears within a surviving window. Stop input and close that view on loss. Never use a title to choose a target or to grant input permissions. No shared fill or sizing option is changed.

#### Explicitly closing a window

Only for a helper advertising `close-window.guarded`, request `close_window` with integer `protocol_version` 1 and the exact `key`, `pane_lstart`, `session` and integer `window` from a fresh snapshot. This first call returns a `preview`. Show the host, session, window, all panes, linked views and whether the last window will end the session. Wait for explicit user confirmation. Closing the window terminates its shells and can lose unsaved work.

To proceed within 60 seconds, repeat those fields with `confirmed` set to JSON true and the returned `preview_id` and `issued_at`. Acknowledgment includes `closed` and the original `preview_id`. The helper rechecks pane and foreground identities, window identity, membership and links before targeting the window by ID. Links to unrelated project sessions block the action. On any failure or lost response, refresh and obtain a new preview. Never retry based on the window number or title. Detaching a view requires no such operation.

#### Explicitly closing a session

When `describe` includes `close-session.guarded`, send the same four exact target fields and integer version 1 with `action="close_session"`. The target pane must still belong to the selected session. The returned `preview.windows` contains every window and its panes, including the foreground commands and number of private links. Display the exact host and session, all affected windows and panes and a warning about unsaved work. A request to hide a session never uses this action.

Only after explicit confirmation within 60 seconds, repeat the same target with `confirmed=true`, `preview_id` and `issued_at`. The helper checks the entire session and its links, then tests the full membership again on the server queue before issuing commands addressed to the previewed IDs. A normal link to another project blocks closure. Private linked views lose the selected windows. The limits are 128 windows, 128 panes per window and 512 panes total. Lost replies and server errors require a fresh inventory. This operation cannot roll back terminated processes.

With `close-session.verified-links`, a peer must share the actual tmux group or be a one-window private view linked to an expected pane in this session. The helper rejects lookalike names. The last server-side comparison includes session identities, window membership and the foreground command in every pane. An external process can still exit or change after a check. Confirm only when the work can be stopped safely.

#### Checking for a later user turn

A helper advertising `receipts.continued` accepts `receipt_activity` with integer version 1 and `ids`, an array of 1–256 distinct receipt digests. The read-only response includes `status` (`ok`, `partial` or `unavailable`) and `continued` rows with `id`, `pane`, `agent`, `stamp` and `continued_at`. Check live pane and foreground identities again before removing a notification. For Codex, `receipts.nonempty-turn` requires a nonempty user message following the specific completion. A thread can move to another terminal. A helper advertising `receipts.foreground-turn` also returns `writer` with `fg_pid` and `fg_lstart` for a Codex notification when the original foreground process group holds the thread's exclusive writer lock. Verify both fields against the pane and confirm that the user submitted input in that terminal before clearing the notification. A missing writer, a shared lock or a moved conversation needs manual review. The query leaves the original unread list intact. Errors and missing evidence keep the notification.

Interactive hooks record the timestamp of new work after a completion in the same pane, owner and conversation. For explicitly requested Codex receipts the helper consults the local thread index and the last 4 MiB of its matching session log for the exact completed turn followed by a later user message. The response omits text, paths and conversation identifiers. Viewing a terminal, new output or another completion alone does not count as input.

#### Interpreting a visible wait

A plain input prompt has `wait_kind="prompt"`, a pending question has `question`, and a feedback choice has `survey`. A visible command permission menu with run and cancel options and navigation controls reports `state="waiting"` and `wait_kind="approval"`. Its hint expires when the program resumes or another prompt replaces it. In an AGY foreground, numbered command choices can include multiple lines describing where an approval applies. The helper checks their order, the cancel option and the navigation controls. Continued work or a new prompt below the menu supersedes the earlier choice.

Screen hints carry `confidence="inferred"`. They do not grant permission, send input or create completion receipts. Answer in the original terminal. A cropped or unfamiliar menu may go undetected.

#### Explicitly requesting scrollback

When `console_snapshot.scrollback` is advertised, a user-initiated, versioned request may ask for plain text from exactly one pane. Supply the key and start time returned by a fresh status snapshot. Here is a fictional request.

```json
{"action":"console_snapshot","protocol_version":1,"scrollback":{"key":"42:%3:88","pane_lstart":"Fri Jan 2 12:34:56 2026","limit":500}}
```

This separate response has only `ok`, `protocol_version` and `scrollback` (`key`, `pane_lstart`, `alternate`, `text`, `truncated`). The limit is 1–5000 history rows plus the current screen, subject to the server's retained history, a physical cell limit and a 512 KiB UTF-8 text limit. Wrapped lines are joined. Discard the result on any identity mismatch. Do not poll, persist or log it. It can contain secrets. Ordinary status requests still omit the screen. Reading leaves input, copy mode, selections and receipts alone.

### Optional lifecycle hooks

The Claude observer pairs prompt IDs when available. Use the existing Claude setup procedure for interactive sessions. For [Antigravity CLI hooks](https://antigravity.google/docs/hooks/), add an enabled group in the hook editor. Use `exec python3 -B "$HOME/.local/lib/panebell/panebell.py" agy-hook` as a command handler on `PreInvocation` and `Stop`, optionally also on `SessionStart`. Install only on the host running the interactive CLI. No handler grants permission, supplies an answer or requests another turn.

The observer checks the CLI process and its foreground pane. The first invocation of a new turn starts tracking. Only a fully idle `NO_TOOL_CALL` or `ERROR` stop can produce an outcome. Without a matching turn ID, an ordered start and stop are required. Indistinguishable late stops from an earlier turn cannot be resolved reliably in that format. Do not use this signal to dismiss an approval automatically.

## Storage and removal

The host receipt database lives at `~/.local/state/panebell/events.sqlite3`. The Mac stores console presets, session lists, completion inbox state, and custom directory associations in `~/Library/Application Support/PaneBell/` (alongside `~/.config/panebell/config.json` when initialized by `--setup`). No HTTP listener, external account or model call is required. Use your normal macOS Login Items settings (or a personal `LaunchAgent`) to start the app when you sign in.

Quit PaneBell before updating or removing it. Run `./install.sh` again to update cleanly (the previous bundle is archived without a `.app` suffix so LaunchServices always routes URL callbacks to the active app). To uninstall, move `PaneBell.app` to the Trash and remove it from Login Items if you added it. Keep your private settings and receipt database for reinstallation, or remove them yourself when no longer needed.

## Acknowledge a window’s completions

Open **PB → ✓ 新完成 · 未读**. When several results belong together, the menu shows their count on one row. Expand the row and choose **确认本窗口全部完成提醒** for the entire tmux window or **确认本组全部完成提醒** for a project group. Each result is still available individually below that command. The count button in the detail panel performs the same group action. Return acknowledges one result and Escape leaves it unread.

PaneBell uses the live pane identity to find the window, including its other splits. A paired dashboard can link a project group to a window by an explicit session and unique window name. Otherwise the group stays separate. Repeated runs without a group use the exact project ID. Older receipts pick up their group when the dashboard refreshes. The Mac remembers the grouping across restarts.

Only results listed when the control appeared and still in that group are marked as read. Questions, permission requests, other windows and newly arrived results stay in the inbox. PaneBell saves the change locally and retries pending acknowledgements on reconnect.

## Record deliberate WezTerm switches

If you go directly to a WezTerm tab, PaneBell checks the foreground GUI, its terminal connection and the active tmux split. A verified visit removes that split’s earlier reminder from the badge, menu and Notification Center. Switching splits within one tab is detected on the next pane refresh. A new prompt stays unread while you remain there. You still answer it in the original tool.

The optional module below speeds up tab changes. Direct reads also work on pane refreshes without it. If the connection or conversation cannot be verified, the reminder stays available. Desktop notifications and project receipts without a live tmux pane remain independent.

To include manual switches between PaneBell's primary WezTerm project views in **Recently opened**, copy [the optional module](../examples/wezterm-focus.lua) into your WezTerm configuration directory and load it with `require("wezterm-focus")` from your existing configuration. It notifies the running app on foreground changes. The app confirms the active tmux pane before recording it. Background title changes and side-by-side views do not affect this list.

## Agent and desktop notifications

Run `./scripts/install-host.sh` from a checkout on the machine where the tools run. This installs the optional adapters alongside the helper. Copying the Python file alone omits those adapters. Set `helper="$HOME/.local/lib/panebell/panebell.py"` for the commands below. Each installer accepts `--dry-run`.

### Claude Code

Run `python3 "$helper" install-claude` to enable just the [Claude hooks](../examples/claude-hooks.json). The installer respects `CLAUDE_CONFIG_DIR`, saves the initial settings under `~/.local/state/panebell/backups/` and keeps existing hooks. Start a new interactive Claude Code session in tmux and check `python3 "$helper" signals` for a live `claude` pane.

PaneBell observes `AskUserQuestion`, tool permission requests and MCP elicitation. Matching results clear waits. `Stop` and `StopFailure` signal the outcome. A new turn clears the previous result. The observer uses fingerprints to match overlapping requests. Decisions and typed answers stay in Claude Code. This integration targets the interactive main session. [Claude Code hook reference](https://code.claude.com/docs/en/hooks)

### DeepSeek Harness and T3 Code

Enable either name or both on each machine that produces events. This requires Node.js 22.15 or later with native SQLite and Zstandard support. For menu bar launches, place Node in `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin`.

```sh
# Project host
python3 "$helper" enable-apps dsh t3code
python3 "$helper" app-events

# Mac desktop, including when paired with a remote host
mac_helper="$HOME/Applications/PaneBell.app/Contents/Resources/panebell.py"
python3 "$mac_helper" enable-apps dsh t3code
python3 "$mac_helper" app-events
```

PaneBell records activation times in `~/.local/state/panebell/app-sources.json`. It skips older events on first launch. Repeating the command preserves the original times. No client configuration changes are required. Remove a source key to stop reading it. The diagnostics report `absent` when a store has yet to appear, `ready` when readable and `unavailable` when reading failed.

- DeepSeek Harness (DSH) must persist session events under `~/.dsh/sessions` or `$DSH_HOME/sessions`. PaneBell checks the newest 64 updated streams and reads up to 4 MiB from each tail. It tracks approvals, `ask_user_question` and turn outcomes. Cancelled turns clear waits. Mac alerts can bring a running DSH app forward. PaneBell leaves conversation selection to you.
- T3 Code uses a read-only SQLite connection to `~/.t3/userdata/statev2.sqlite` or `state.sqlite`. Set `T3CODE_HOME` in the reader's environment for a custom location. PaneBell checks recent runs and pending runtime requests, excluding archived and deleted threads. [T3 Code run schema](https://github.com/pingdotgg/t3code/blob/main/apps/server/src/persistence/Migrations/055_OrchestrationV2.ts)

Each source reports only an agent name, opaque session and event IDs, state and timestamp. The Mac groups desktop waits under a separate heading. Reading a reminder never answers a prompt. These readers depend on local storage formats. A client that omits events or changes its format can require an adapter update.

### OpenCode

Run `python3 "$helper" install-opencode` for OpenCode 2 or `python3 "$helper" install-opencode --legacy` for OpenCode 1. Start a fresh OpenCode server or interactive session. The installer links a single adapter in `~/.config/opencode/plugins/panebell.js` and respects `OPENCODE_CONFIG_DIR` and `XDG_CONFIG_HOME`. It refuses to replace another plugin. Move the PaneBell link out of the plugin directory before switching adapters or disabling it.

The [server plugin](https://opencode.ai/docs/build/plugins/server/) observes questions, permissions and execution outcomes. Check `signals` for tmux sessions and `app-events` for standalone sessions. Standalone events require the same Node runtime as the other app readers.

### Reading alerts on the Mac

PaneBell sends silent banners by default and keeps an unread count in the menu bar. To opt into sounds, set `"notification_sound": true` in `~/Library/Application Support/PaneBell/connection.json`, keeping the rest of that file intact. Relaunch the app. macOS notification and volume settings still apply.

For optional dashboard integrations, `excluded_project_ids` and `excluded_notice_prefixes` accept arrays of strings in `connection.json`. Both default to empty. For example, `{"excluded_project_ids":["paper-planes-archive"],"excluded_notice_prefixes":["origami/"]}` hides that project and notices with those key prefixes. On launch PaneBell also removes matching entries from the local inbox. Back up the inbox before applying filters if you want to retain them.

The detail panel uses the active display's visible area. Scroll or select the full title and message while the controls stay in view. Escape or the close button leaves the item unread. Return acknowledges it. Run `~/Applications/PaneBell.app/Contents/MacOS/PaneBell --layout-self-test` to exercise the scrolling and controls with synthetic long text.
