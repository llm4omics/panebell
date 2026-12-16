#!/usr/bin/env python3
"""Check the reviewed public inventory in a Git tree, independent of the worktree."""
import argparse
import io
import json
import os
import tempfile
import zipfile
from pathlib import Path
import re
import subprocess
import sys
import tarfile


PUBLIC = set("""
host/panebell-opencode.js host/panebell-opencode-v1.js
.gitattributes .github/workflows/ci.yml .gitignore AGENTS.md CONTRIBUTING.md Info.plist LICENSE README.md README.zh-CN.md
Sources/AppActivity.swift Sources/CompletionGroups.swift Sources/Console.swift Sources/NoticePanel.swift Sources/PresetEditor.swift Sources/ProjectFileMenus.swift Sources/ProjectShortcuts.swift
demo.sh docs/index.html docs/setup.md examples/claude-hooks.json examples/config.json examples/sample-task.sh
examples/wezterm-focus.lua helpers/pb-attach helpers/pb-attach-target helpers/pb-connection helpers/pb-ensure-window
helpers/pb-files helpers/pb-select-target helpers/pb-terminal helpers/pb-tmux-ctl host/panebell-pi.js host/app-activity.cjs host/remote_ensure_window.py
host/remote_reply_activity.py host/remote_tmux_ctl.py install.sh panebell.py scripts/build.sh scripts/check_release.py
scripts/install-host.sh tests/test_panebell.py tests/test_reply_activity.py tests/test_terminal_and_tmux.py
""".split())
DISTRIBUTION = set("""
host/panebell-opencode.js host/panebell-opencode-v1.js
LICENSE README.md README.zh-CN.md Info.plist Sources/AppActivity.swift Sources/CompletionGroups.swift Sources/Console.swift Sources/NoticePanel.swift Sources/PresetEditor.swift
Sources/ProjectFileMenus.swift Sources/ProjectShortcuts.swift demo.sh docs/setup.md examples/claude-hooks.json
examples/config.json examples/sample-task.sh examples/wezterm-focus.lua helpers/pb-attach helpers/pb-attach-target
helpers/pb-connection helpers/pb-ensure-window helpers/pb-files helpers/pb-select-target helpers/pb-terminal
helpers/pb-tmux-ctl host/panebell-pi.js host/app-activity.cjs host/remote_ensure_window.py host/remote_reply_activity.py host/remote_tmux_ctl.py install.sh
panebell.py scripts/build.sh scripts/install-host.sh
""".split())
RELEASE_IDENTITY = ("PaneBell contributors", "maintainers" + "@panebell.invalid")
# Reviewed before these files were retired. Only the frozen ancestry may
# contain these exact blobs. The current tree always uses PUBLIC alone.
LEGACY_TIP = "615e51e88648b6bbfcf451d5a0cc37acdc7a062b"
RETIRED_BLOBS = {
    "Sources/Menu.swift": {"4cb4e6bba9986de4941e9153c3485481cb8d8bc8", "19768be540a4a225c75cf82446dbb0328bcf2311"},
    "Sources/Models.swift": {"d32c5063d385d894e35106ff0f8c9997eb1d152f"},
}
LEGACY_OFFSETS = {
    "23f6befe6ddbfa1707a8fb34ecd605468d0a869b": "-0800",
    "62a046e254648825b6cb661f75d0379f98919c0c": "-0800",
}
PATTERNS = {
    "named home directory": r"(?:/(?:Users|home)/|[A-Za-z]:[\\/]Users[\\/])[\w.-]+(?:[/\\]|\b)",
    "machine-specific mounted volume": r"/(?:Volumes|mnt|media)/[\w.-]+/",
    "private network address": r"\b(?:10|127)\.\d{1,3}\.\d{1,3}\.\d{1,3}\b|\b172\.(?:1[6-9]|2\d|3[01])\.\d+\.\d+\b|\b192\.168\.\d+\.\d+\b|\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+\b",
    "private key or access token": r"-----BEGIN (?:OPENSSH|RSA|EC|DSA|ENCRYPTED) PRIVATE KEY-----|\b(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]{16,}\b",
    "personal email": r"[\w.+-]+@[\w.-]+\.[a-zA-Z]{2,}",
}


def git(*args):
    return subprocess.check_output(["git", *args])


def check(ref, require_all=True, *, legacy_commits=()):
    tree = git("rev-parse", "--verify", ref+"^{tree}").decode().strip()
    records = git("ls-tree", "-rz", tree).split(b"\0")
    seen, errors = set(), []
    for record in filter(None, records):
        stat, name = record.split(b"\t", 1)
        mode, kind, oid = stat.decode().split()
        name = name.decode()
        seen.add(name)
        retired = not require_all and ref in legacy_commits and oid in RETIRED_BLOBS.get(name, ())
        if (name not in PUBLIC and not retired) or mode not in ("100644", "100755") or kind != "blob":
            errors.append(name+": unreviewed release entry")
            continue
        executable = name.endswith(".sh") or name.startswith("helpers/pb-") or name in {"panebell.py", "scripts/check_release.py"}
        if mode != ("100755" if executable else "100644"):
            errors.append(name+": incorrect release file permissions")
        blob = git("cat-file", "blob", oid)
        try:
            body = blob.decode()
            if "\0" in body or len(blob) > 256000:
                raise ValueError()
        except (UnicodeError, ValueError):
            errors.append(name+": expected reviewed text")
            continue
        for label, expr in PATTERNS.items():
            if re.search(expr, body):
                errors.append(name+": "+label)
        if name == "examples/config.json":
            example = json.loads(body)
            if example.get("sshHost") or [(p["name"],p["path"]) for p in example["projects"]] != [
                    ("Paper Planes","~/Sandbox/paper-planes"),("Lantern Atlas","~/Sandbox/lantern-atlas")]:
                errors.append(name+": expected fictional demo settings")
    if require_all:
        errors.extend("missing: "+name for name in sorted(PUBLIC-seen))
    return errors


def check_history(ref):
    if git("rev-parse", "--is-shallow-repository").strip() == b"true":
        return ["Full Git history is required for --history"]
    commits = git("rev-list", ref).decode().splitlines()
    legacy = set(git("rev-list", LEGACY_TIP).decode().splitlines()) if LEGACY_TIP in commits else set()
    errors = []
    for commit in commits:
        prefix = commit[:10] + ": "
        errors.extend(prefix + error for error in check(commit, require_all=False, legacy_commits=legacy))
        record = git("show", "-s", "--format=%an%x00%ae%x00%cn%x00%ce%x00%ai%x00%ci%x00%B", commit)
        author, email, committer, address, authored, committed, message = record.decode().split("\0", 6)
        if (author, email, committer, address) != RELEASE_IDENTITY * 2:
            errors.append(prefix + "release history has an unreviewed author or committer")
        offset = LEGACY_OFFSETS.get(commit, "+0000")
        if any(stamp.split()[-1] != offset for stamp in (authored, committed)):
            errors.append(prefix + "release history has an unreviewed non-UTC offset")
        errors.extend(prefix + label for label, expr in PATTERNS.items() if re.search(expr, message))
    return errors


def release_bytes(ref):
    """Encode only reviewed Git blobs; fixed metadata makes even appended bytes detectable."""
    tree = git("rev-parse", "--verify", ref+"^{tree}").decode().strip()
    result = io.BytesIO()
    exported = io.BytesIO(git("archive", "--format=tar", tree))
    with tarfile.open(fileobj=exported, mode="r:") as source, \
            zipfile.ZipFile(result, "w", compression=zipfile.ZIP_STORED) as archive:
        entries = [item for item in source if not item.isdir()]
        if sorted(item.name for item in entries) != sorted(DISTRIBUTION):
            raise ValueError("Git archive and distribution inventories differ. Check .gitattributes")
        for name in sorted(DISTRIBUTION):
            record = git("ls-tree", tree, "--", name).split(b"\t")[0].split()
            mode, kind, oid = record
            if mode not in (b"100644", b"100755") or kind != b"blob":
                raise ValueError("Unexpected distribution entry: " + name)
            blob = git("cat-file", "blob", oid)
            item = source.getmember(name)
            if (not item.isfile() or bool(item.mode & 0o111) != (mode == b"100755")
                    or source.extractfile(item).read() != blob):
                raise ValueError("Git archive differs from reviewed blob or permissions: " + name)
            info = zipfile.ZipInfo("PaneBell/" + name, (1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = int(mode, 8) << 16
            archive.writestr(info, blob)
    return result.getvalue()


def write_archive(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(content)
    os.replace(out.name, path)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ref", nargs="?", default="HEAD")
    parser.add_argument("--history", action="store_true", help="Also inspect all reachable commits")
    parser.add_argument("--write-zip", type=Path, help="Write a reproducible user source release")
    parser.add_argument("--verify-zip", type=Path, help="Verify the complete release ZIP, including its metadata")
    args = parser.parse_args()
    errors = check(args.ref)
    if args.history:
        errors.extend(check_history(args.ref))
    if errors:
        sys.exit("\n".join(errors))
    if args.write_zip or args.verify_zip:
        expected = release_bytes(args.ref)
        if args.write_zip:
            write_archive(args.write_zip, expected)
        if args.verify_zip and args.verify_zip.read_bytes() != expected:
            sys.exit("ZIP differs from canonical distribution bytes or metadata")
        print("User distribution verified:", len(DISTRIBUTION), "files")
    print("Public release inventory verified:", len(PUBLIC), "files")
