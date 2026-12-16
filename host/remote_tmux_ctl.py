#!/usr/bin/env python3
"""Remote PaneBell tmux management endpoint: safe window rename and 4-gate idle temporary window cleanup."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys

SHELL_COMMANDS = {"bash", "zsh", "sh", "-bash", "-zsh", "fish", "dash"}
TEMP_NAME_RE = re.compile(
    r"^(?:[a-z0-9_-]+_task)[_-][0-9a-f_-]+$",
    re.I,
)
SAFE_WINDOW_NAME_RE = re.compile(r"^[A-Za-z0-9_.\u4e00-\u9fff-]+$")
SCOPE = "*"


def is_trial_scope() -> bool:
    return SCOPE != "*"


def run_tmux(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["tmux", *args],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def refresh_all_clients() -> None:
    clients = run_tmux("list-clients", "-F", "#{client_name}", check=False)
    for cname in clients.stdout.splitlines():
        cname = cname.strip()
        if cname:
            run_tmux("refresh-client", "-t", cname, "-S", check=False)


def has_child_processes(pid: int) -> bool:
    # Check Linux /proc/<pid>/task/*/children first (fast, zero fork), fallback to pgrep -P
    task_dir = Path(f"/proc/{pid}/task")
    if task_dir.is_dir():
        try:
            for children_file in task_dir.glob("*/children"):
                if children_file.read_text().strip():
                    return True
            return False
        except OSError:
            pass
    res = subprocess.run(
        ["pgrep", "-P", str(pid)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return res.returncode != 1


def active_client_window_ids() -> set[str]:
    """Return window_ids currently displayed on any attached client (base or __mac view)."""
    res = run_tmux("list-clients", "-F", "#{window_id}", check=False)
    if res.returncode != 0:
        raise RuntimeError("无法核验当前客户端，已跳过窗口清理")
    return {w.strip() for w in res.stdout.splitlines() if w.strip()}


def is_reclaimable_temp_window(
    row: dict[str, object],
    viewed_window_ids: set[str],
    child_checker=has_child_processes,
) -> bool:
    """Strict 4-gate check: temporary identity + 1 pane + idle shell + 0 children & not actively viewed."""
    wid = str(row["window_id"])
    name = str(row["window_name"])
    temp_flag = str(row.get("temporary_task") or "")
    preset_id = str(row.get("preset_id") or "")
    panes_count = int(row["window_panes"])
    cmd = str(row["pane_current_command"])
    pid = int(row["pane_pid"])
    dead = str(row.get("pane_dead") or "0") == "1"

    # Gate 1: Must be a temporary task window, NEVER a permanent preset window
    if preset_id:
        return False
    if temp_flag != "1" and not TEMP_NAME_RE.match(name):
        return False

    # Gate 2: Single pane only
    if panes_count != 1:
        return False

    # Gate 3: Not currently on screen in an attached client
    if wid in viewed_window_ids:
        return False

    # Gate 4: Either dead pane OR idle shell with ZERO child processes
    if dead:
        return True
    if cmd not in SHELL_COMMANDS:
        return False
    if child_checker(pid):
        return False
    return True


def windows_linked_outside_trial() -> set[str]:
    rows = run_tmux("list-windows", "-a", "-F", "#{session_name} #{window_id}")
    outside = set()
    for line in rows.stdout.splitlines():
        session, wid = line.rsplit(" ", 1)
        if session != SCOPE and not session.startswith(SCOPE + "__mac-trial"):
            outside.add(wid)
    return outside


def collect_idle_temp_windows() -> list[dict[str, object]]:
    fmt = (
        "#{session_name}\t#{window_id}\t#{window_index}\t#{window_name}\t"
        "#{window_panes}\t#{pane_pid}\t#{pane_current_command}\t#{pane_current_path}\t"
        "#{pane_dead}\t#{@temporary_task}\t#{@preset_id}"
    )
    res = run_tmux("list-panes", "-a", "-F", fmt, check=False)
    if res.returncode != 0:
        return []

    trial_only = is_trial_scope()
    viewed = active_client_window_ids()
    if trial_only:
        viewed |= windows_linked_outside_trial()
    seen_wids: set[str] = set()
    candidates: list[dict[str, object]] = []
    for line in res.stdout.splitlines():
        cols = line.split("\t")
        if len(cols) < 11:
            continue
        sess = cols[0]
        if trial_only:
            if sess != SCOPE:
                continue
        elif "__mac" in sess or sess.startswith("pb-view-"):
            continue
        wid = cols[1]
        if wid in seen_wids:
            continue
        seen_wids.add(wid)
        row = {
            "session": sess,
            "window_id": wid,
            "window_index": int(cols[2]),
            "window_name": cols[3],
            "window_panes": int(cols[4]),
            "pane_pid": int(cols[5]),
            "pane_current_command": cols[6],
            "path": cols[7],
            "pane_dead": cols[8],
            "temporary_task": cols[9],
            "preset_id": cols[10],
        }
        if is_reclaimable_temp_window(row, viewed):
            candidates.append({
                "session": sess,
                "window_id": wid,
                "window_index": row["window_index"],
                "window_name": row["window_name"],
                "path": row["path"],
                "command": row["pane_current_command"],
            })
    candidates.sort(key=lambda r: (str(r["session"]), int(r["window_index"])))
    return candidates


def op_rename(payload: dict[str, object]) -> dict[str, object]:
    target = str(payload.get("target") or "").strip()
    new_name = str(payload.get("new_name") or "").strip()
    m = re.fullmatch(r"([A-Za-z0-9_-]+):([0-9]+)(?:\.[0-9]+)?", target)
    if not m:
        raise ValueError(f"无效的窗口目标：{target}")
    if is_trial_scope() and m.group(1) != SCOPE:
        raise ValueError("请在 PaneBell 试用会话中测试窗口重命名。")
    if not new_name or len(new_name) > 48 or not SAFE_WINDOW_NAME_RE.fullmatch(new_name):
        raise ValueError("窗口名需为 1~48 位中英文、数字、下划线、点或连字符。")

    raw_session, win_idx = m.group(1), m.group(2)
    if raw_session.startswith("pb-view-"):
        raise ValueError(f"无效的窗口目标：{target}")
    base_session = raw_session.split("__mac")[0]
    info = run_tmux("display-message", "-p", "-t", f"={base_session}:{win_idx}", "#{window_id}", check=False)
    if info.returncode != 0 or not info.stdout.strip():
        raise RuntimeError(f"未找到目标窗口：{base_session}:{win_idx}")
    wid = info.stdout.strip()

    if is_trial_scope() and wid in windows_linked_outside_trial():
        raise ValueError("该窗口同时属于现用会话。")
    run_tmux("rename-window", "-t", wid, new_name)
    run_tmux("set-window-option", "-t", wid, "automatic-rename", "off", check=False)
    run_tmux("set-window-option", "-t", wid, "allow-rename", "off", check=False)
    refresh_all_clients()
    return {
        "ok": True,
        "window_id": wid,
        "session": base_session,
        "window_index": int(win_idx),
        "new_name": new_name,
    }


def op_close_idle_temp(payload: dict[str, object]) -> dict[str, object]:
    requested_ids = set(str(x) for x in (payload.get("window_ids") or []))
    # Re-verify every candidate live right before closing so any newly-busy window is protected!
    fresh_candidates = {str(c["window_id"]): c for c in collect_idle_temp_windows()}
    closed = []
    skipped = []
    for wid in sorted(requested_ids):
        cand = fresh_candidates.get(wid)
        if cand is None:
            skipped.append(wid)
            continue
        res = run_tmux("kill-window", "-t", wid, check=False)
        if res.returncode == 0:
            closed.append(cand)
        else:
            skipped.append(wid)
    refresh_all_clients()
    return {"ok": True, "closed": closed, "skipped": skipped}


def handle(payload: dict[str, object]) -> dict[str, object]:
    op = payload.get("op")
    if op == "rename":
        return op_rename(payload)
    if op == "list_idle_temp":
        return {"ok": True, "windows": collect_idle_temp_windows()}
    if op == "close_idle_temp":
        return op_close_idle_temp(payload)
    raise ValueError(f"Unsupported tmux control op: {op}")


def main() -> int:
    try:
        payload = json.loads(sys.stdin.read(65536))
        if not isinstance(payload, dict):
            raise ValueError("Payload must be a JSON object")
        res = handle(payload)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 1


if __name__ == "__main__":
    SCOPE = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else "*"
    if SCOPE != "*" and not re.fullmatch(r"pb_trial_[0-9a-f]{8}", SCOPE):
        sys.exit("Invalid tmux control scope")
    sys.exit(main())
