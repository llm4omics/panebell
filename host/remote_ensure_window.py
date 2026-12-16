#!/usr/bin/env python3
"""Remote endpoint for PaneBell: reads JSON request on stdin, outputs JSON on stdout."""
from __future__ import annotations

import fcntl
import json
import os
import stat
import subprocess
import sys
import time

ALLOWED_HELPERS = set()
CREATED_WINDOW = "#{window_id}\t#{window_index}\ttmux:#{pid}:#{pane_id}:#{pane_pid}"


def run_tmux(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["tmux", *args],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def choose_slot(preferred_index: int, used_indices: set[int], overflow_min: int) -> int:
    if preferred_index not in used_indices:
        return preferred_index
    slot = max(1, overflow_min)
    while slot in used_indices:
        slot += 1
    return slot


def open_window_lock():
    runtime = os.environ.get("XDG_RUNTIME_DIR", "")
    if os.path.isabs(runtime) and os.path.isdir(runtime):
        info = os.stat(runtime)
        if info.st_uid != os.getuid() or info.st_mode & 0o077 or not os.access(runtime, os.W_OK | os.X_OK):
            runtime = ""
    else:
        runtime = ""
    if not runtime:
        runtime = os.path.expanduser("~/.cache")
        os.makedirs(runtime, mode=0o700, exist_ok=True)
    path = os.path.join(runtime, "panebell-open.lock")
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(fd)
        raise OSError("Invalid PaneBell window lock")
    return os.fdopen(fd, "r+")


def ensure_window(payload: dict[str, object]) -> tuple[dict[str, object] | None, int, str]:
    if not payload.get("by_directory"):
        return _ensure_window(payload)
    # Serialize the lookup/create decision for two overlapping shortcut clicks.
    try:
        lock = open_window_lock()
    except OSError as exc:
        return None, 73, f"Cannot open PaneBell window lock: {exc}\n"
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _open_directory(payload)


def _open_directory(payload: dict[str, object]) -> tuple[dict[str, object] | None, int, str]:
    session = str(payload["session"])
    view = str(payload.get("view_session") or session)
    path = os.path.expanduser(str(payload["working_directory"]))
    root = os.path.realpath(path)
    selected = payload.get("selected_pane")
    candidates = []
    if run_tmux("has-session", "-t", f"={session}", check=False).returncode == 0:
        fmt = "#{pid}:#{pane_id}:#{pane_pid}\t#{window_index}\t#{pane_index}\t#{pane_dead}\t#{@preset_id}\t#{window_name}\t#{pane_current_path}"
        listed = run_tmux("list-panes", "-s", "-t", f"={session}", "-F", fmt, check=False)
        if listed.returncode:
            return None, 69, listed.stderr or "could not verify live windows"
        for line in listed.stdout.splitlines():
            identity, win, pane, dead, binding, name, cwd = line.split("\t", 6)
            key = "tmux:" + identity
            # Explicit live-window actions follow a pane; saved projects follow their directory.
            same_tree = os.path.isabs(cwd) and os.path.commonpath([root, os.path.realpath(cwd)]) == root
            if dead != "0" or not (same_tree or (payload.get("exact_pane") and key == selected)):
                continue
            candidates.append({"key": key, "name": name, "path": cwd, "window": int(win), "pane": int(pane)})
    if selected:
        candidates = [row for row in candidates if row["key"] == selected]
        if not candidates:
            return None, 69, "所选窗格已关闭或工作目录已变更，请重新打开项目。"
    if len(candidates) > 1:
        return {"choices": candidates}, 0, ""
    if candidates:
        row = candidates[0]
        spec = f"{row['window']}.{row['pane']}"
        if run_tmux("has-session", "-t", f"={view}", check=False).returncode == 0:
            pane_id = row["key"].split(":")[2]
            result = run_tmux("select-window", "-t", f"={view}:{row['window']}", check=False)
            if result.returncode == 0:
                result = run_tmux("select-pane", "-t", pane_id, check=False)
            if result.returncode:
                return None, 69, result.stderr or "所选窗口已关闭。"
        return {"ok": True, "base_target": f"{session}:{spec}", "view_target": f"{view}:{spec}",
                "pane_key": row["key"], "created_window": False}, 0, ""
    if payload.get("recipe_started"):
        return None, 69, "专用启动程序未打开保存的项目目录，请检查预设。"
    return _ensure_window(payload)


def _created_directory_pane(target: str, window_id: str, key: str, root: str) -> int | None:
    # Keep the directory lock until a second shortcut can see the real cwd.
    # A changed pane, window or server must never be substituted for this one.
    fmt = "#{window_id}\ttmux:#{pid}:#{pane_id}:#{pane_pid}\t#{pane_dead}\t#{pane_index}\t#{pane_current_path}"
    for delay in (0, .01, .02, .04, .08, .15, .25, .45):
        if delay:
            time.sleep(delay)
        result = run_tmux("display-message", "-p", "-t", target, fmt, check=False)
        parts = result.stdout.removesuffix("\n").split("\t", 4)
        if result.returncode or len(parts) != 5 or parts[:3] != [window_id, key, "0"]:
            return None
        index, path = parts[3:]
        if index.isdecimal() and os.path.isabs(path) and os.path.realpath(path) == root:
            return int(index)
    return None


def _ensure_window(payload: dict[str, object]) -> tuple[dict[str, object] | None, int, str]:
    session = str(payload["session"])
    preferred_index = int(payload["preferred_index"])
    window_name = str(payload["window_name"])
    working_directory = os.path.expanduser(str(payload["working_directory"]))
    preset_id = str(payload.get("preset_id") or "")
    view_session = str(payload.get("view_session") or "")
    always_new = bool(payload.get("always_new", False))
    overflow_min = max(1, int(payload.get("overflow_min", 20)))
    ensure_helper = str(payload.get("ensure_helper") or "")

    if ensure_helper:
        if ensure_helper not in ALLOWED_HELPERS or not os.access(ensure_helper, os.X_OK):
            return None, 72, f"disallowed or missing ensure helper: {ensure_helper}\n"
        res = subprocess.run(
            [ensure_helper, "--ensure"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            return None, res.returncode, res.stderr or f"ensure helper failed: {ensure_helper}\n"

        if payload.get("by_directory"):
            return _open_directory(dict(payload, ensure_helper="", recipe_started=True))

    if not os.path.isdir(working_directory):
        return None, 72, f"working directory does not exist: {working_directory}\n"

    start_dir = working_directory.replace("#", "##")
    created_key = ""
    created_session = False
    created_window = False
    window_id = ""
    window_index: int | None = None

    has_sess = run_tmux("has-session", "-t", f"={session}", check=False)
    if has_sess.returncode != 0:
        res = run_tmux(
            "new-session", "-d", "-P", "-F", CREATED_WINDOW,
            "-s", session, "-n", window_name, "-c", start_dir,
            check=False,
        )
        if res.returncode != 0:
            return None, 69, res.stderr or f"failed to create tmux session: {session}\n"
        created_session = True
        created_window = True
        window_id, index, created_key = res.stdout.strip().split("\t")
        cur_idx = int(index)
        if cur_idx != preferred_index:
            mv = run_tmux("move-window", "-s", window_id, "-t", f"={session}:{preferred_index}", check=False)
            window_index = preferred_index if mv.returncode == 0 else cur_idx
        else:
            window_index = cur_idx
    else:
        listed = run_tmux(
            "list-windows", "-t", f"={session}",
            "-F", "#{window_id}\t#{window_index}\t#{window_name}\t#{@preset_id}",
        )
        rows: list[tuple[str, int, str, str]] = []
        used_indices: set[int] = set()
        for raw in listed.stdout.splitlines():
            cols = raw.split("\t")
            if len(cols) >= 3:
                wid, widx, wname = cols[0], int(cols[1]), cols[2]
                wpid = cols[3] if len(cols) >= 4 else ""
                rows.append((wid, widx, wname, wpid))
                used_indices.add(widx)

        if not always_new and not payload.get("by_directory"):
            if preset_id:
                for wid, widx, wname, wpid in rows:
                    if wpid == preset_id:
                        window_id, window_index = wid, widx
                        break
            if window_index is None:
                for wid, widx, wname, wpid in rows:
                    if wname == window_name:
                        window_id, window_index = wid, widx
                        break

        if window_index is None:
            slot = choose_slot(preferred_index, used_indices, overflow_min)
            res = run_tmux(
                "new-window", "-d", "-P", "-F", CREATED_WINDOW,
                "-t", f"={session}:{slot}", "-n", window_name, "-c", start_dir,
                check=False,
            )
            if res.returncode != 0:
                res = run_tmux(
                    "new-window", "-d", "-P", "-F", CREATED_WINDOW,
                    "-t", f"={session}:", "-n", window_name, "-c", start_dir,
                )
            window_id, index, created_key = res.stdout.strip().split("\t")
            window_index = int(index)
            created_window = True

    if window_id:
        run_tmux("set-window-option", "-t", window_id, "automatic-rename", "off", check=False)
        run_tmux("set-window-option", "-t", window_id, "allow-rename", "off", check=False)
        if preset_id and not always_new:
            run_tmux("set-window-option", "-t", window_id, "@preset_id", preset_id, check=False)
        elif always_new:
            run_tmux("set-window-option", "-t", window_id, "@temporary_task", "1", check=False)

    target = f"={session}:{window_index}"
    if created_window and payload.get("by_directory"):
        pane_index = _created_directory_pane(target, window_id, created_key, os.path.realpath(working_directory))
        if pane_index is None:
            return None, 69, "Could not confirm the new pane in the requested directory.\n"
        pane_key = created_key
    else:
        panes = run_tmux(
            "list-panes", "-t", target,
            "-F", "#{pane_index}\t#{pane_active}\ttmux:#{pid}:#{pane_id}:#{pane_pid}",
            check=False,
        )
        pane_index = 0
        pane_key = ""
        for line in panes.stdout.splitlines():
            cols = line.split("\t")
            if len(cols) >= 2 and cols[1] == "1":
                pane_key = cols[2] if len(cols) > 2 else ""
                pane_index = int(cols[0])
                break

    view_attached = False
    if view_session:
        has_view = run_tmux("has-session", "-t", f"={view_session}", check=False)
        if has_view.returncode == 0:
            clients = run_tmux("list-clients", "-t", f"={view_session}", "-F", "#{client_name}", check=False)
            if clients.returncode == 0 and clients.stdout.strip():
                view_attached = True
                run_tmux("select-window", "-t", f"={view_session}:{window_index}", check=False)
    else:
        run_tmux("select-window", "-t", f"={session}:{window_index}", check=False)
        run_tmux("select-pane", "-t", f"={session}:{window_index}.{pane_index}", check=False)

    return {
        "ok": True,
        "session": session,
        "view_session": view_session or session,
        "window_index": window_index,
        "pane_index": pane_index,
        "pane_key": pane_key,
        "base_target": f"{session}:{window_index}.{pane_index}",
        "view_target": f"{view_session or session}:{window_index}.{pane_index}",
        "view_attached": view_attached,
        "created_session": created_session,
        "created_window": created_window,
    }, 0, ""


def main() -> int:
    payload = json.loads(sys.stdin.read(65536))
    result, code, err_msg = ensure_window(payload)
    if code != 0 or result is None:
        sys.stderr.write(err_msg)
        return code
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    ALLOWED_HELPERS.update(json.loads(sys.argv[1]))
    sys.exit(main())
