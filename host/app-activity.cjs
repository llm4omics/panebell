// Read local state on demand. The wire format contains no paths, prompts, answers or tool arguments.
"use strict";
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const crypto = require("node:crypto");
const zlib = require("node:zlib");

const home = os.homedir();
const fingerprint = value => crypto.createHash("sha256").update(String(value)).digest("hex").slice(0, 32);
const seconds = value => typeof value === "number" ? value / 1000 : Date.parse(value) / 1000;
const list = dir => {
    try { return fs.readdirSync(dir, { withFileTypes: true }); }
    catch (error) { if (error.code === "ENOENT") return []; throw error; }
};

function row(agent, session, token, state, stamp) {
    return { agent, sid: fingerprint(session), event: fingerprint([agent, session, token, state]),
             state, stamp: seconds(stamp) };
}

// DSH appends independent Zstandard frames. A writer may still be finishing the last frame.
// Decode in reverse to stop once the newest turn is accounted for, even for a very long chat.
const magic = Buffer.from([0x28, 0xb5, 0x2f, 0xfd]);
const maxTail = 4 * 1024 * 1024;
function *records(filename) {
    const compressed = filename.endsWith(".zstd");
    const fd = fs.openSync(filename, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
    try {
        const stat = fs.fstatSync(fd);
        if (!stat.isFile() || !stat.size) return;
        const length = Math.min(stat.size, maxTail);
        const tail = Buffer.alloc(length);
        if (fs.readSync(fd, tail, 0, length, stat.size - length) !== length) return;
        const head = stat.size === length ? tail : Buffer.alloc(65536);
        if (head !== tail) fs.readSync(fd, head, 0, head.length, 0);
        const first = compressed ? zlib.zstdDecompressSync(head, { maxOutputLength: maxTail }) : head;
        const header = JSON.parse(first.toString("utf8", 0, first.indexOf(10)));
        if (header.type !== "session" || header.delegationDepth > 0 || header.origin === "subagent" || !header.id) return;
        let end = length;
        while (end > 0) {
            const start = compressed ? tail.lastIndexOf(magic, end - 1) : 0;
            if (start < 0) break;
            let chunk = tail.subarray(start, end);
            if (compressed) {
                try { chunk = zlib.zstdDecompressSync(chunk, { maxOutputLength: 16 * 1024 * 1024 }); }
                catch (error) {
                    if (end !== length || error.code !== "Z_BUF_ERROR") throw error;
                    end = start;
                    continue;
                }
            }
            const lines = chunk.toString().split("\n");
            // Only newline-terminated rows are committed. Ignore a partial first/last line.
            const floor = !compressed && end < stat.size ? 1 : 0;
            for (let i = lines.length - 2; i >= floor; --i) {
                if (!lines[i] || !/["](?:turn\/(?:start|end)|approval\/(?:asked|decided)|tool\/(?:call|result)|session\/end-seed)["]/.test(lines[i])) continue;
                const record = JSON.parse(lines[i]);
                if (record.type === "session/end-seed") return;
                yield record;
            }
            end = start;
        }
    } finally { fs.closeSync(fd); }
}

function dshState(filename, sid) {
    const resolved = new Set();
    let resume;
    for (const entry of records(filename)) {
        const { seq, type, time, data } = entry;
        if (!Number.isSafeInteger(seq) || !Number.isFinite(time) || !data) continue;
        const result = state => row("dsh", sid, seq, state, time);
        if (type === "turn/end") {
            // A resolution after this boundary belongs to newer work, even if no
            // corresponding start was persisted (server-side dialogs can do this).
            if (resume) return resume;
            const reason = data.reason?.kind || data.reason;
            const state = { completed: "done", error: "error", blocked: "error", "max-tokens": "error",
                            aborted: "idle", interrupted: "idle", cancelled: "idle" }[reason];
            return state ? result(state) : undefined;
        }
        if (type === "turn/start") return resume || result("working");
        if (type === "approval/decided" || type === "tool/result") {
            const id = type === "approval/decided" ? data.id : data.message?.toolCallId;
            if (id) resolved.add(id);
            resume ??= result("working");
        } else if (type === "approval/asked" && data.id && !resolved.has(data.id)) {
            return result(data.toolName === "ask_user_question" ? "question" : "permission");
        } else if (type === "tool/call" && data.name === "ask_user_question" && data.callId &&
                   !resolved.has(data.callId)) {
            return result("question");
        }
    }
    return resume;
}

function dsh(since) {
    const root = path.join(process.env.DSH_HOME || path.join(home, ".dsh"), "sessions");
    if (!fs.existsSync(root)) return null;
    const files = [];
    for (const workspace of list(root).filter(e => e.isDirectory())) {
        const dir = path.join(root, workspace.name);
        for (const session of list(dir).filter(e => e.isDirectory())) {
            const folder = path.join(dir, session.name);
            for (const file of list(folder)) {
                if (!file.isFile() || !/^session(?:\.v\d+)?\.jsonl(?:\.zstd)?$/.test(file.name)) continue;
                const name = path.join(folder, file.name);
                const modified = fs.statSync(name).mtimeMs;
                if (modified >= since * 1000) files.push({name, modified, sid: session.name});
            }
        }
    }
    const out = [];
    let failed = 0;
    for (const file of files.sort((a, b) => b.modified - a.modified).slice(0, 64)) {
        try {
            const current = dshState(file.name, file.sid);
            if (current) out.push(current);
        } catch { failed++; } // Isolate damaged, incompatible or concurrently updated logs.
    }
    if (failed && !out.length) throw new Error("No readable DSH event stream");
    return out;
}

function t3code() {
    const dir = path.join(process.env.T3CODE_HOME || path.join(home, ".t3"), "userdata");
    const file = ["statev2.sqlite", "state.sqlite"].map(f => path.join(dir, f)).find(f => fs.existsSync(f));
    if (!file) return null;
    if (!fs.lstatSync(file).isFile()) throw new Error("Unexpected T3 store");
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(file, { readOnly: true, allowExtension: false });
    try {
        db.exec("PRAGMA query_only=ON; PRAGMA busy_timeout=150; BEGIN");
        const present = table => !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(table);
        const v2 = present("orchestration_v2_projection_runs");
        const prefix = v2 ? "orchestration_v2_projection_" : "projection_";
        const runs = prefix + (v2 ? "runs" : "turns");
        if (!present(runs)) throw new Error("Unknown T3 schema");
        const active = db.prepare("SELECT * FROM pragma_table_info(?)").all(prefix + "threads")
            .map(r => r.name).filter(k => ["deleted_at", "archived_at"].includes(k));
        const requests = prefix + (v2 ? "runtime_requests" : "pending_approvals");
        const q = present(requests) && db.prepare("SELECT " +
            (v2 ? "runtime_request_id AS id,kind" : "request_id AS id,'permission' AS kind") +
            ", created_at FROM " + requests + " WHERE thread_id=? AND status='pending' AND resolved_at IS NULL" +
            " AND created_at>=? ORDER BY created_at DESC LIMIT 16");
        const recent = db.prepare("SELECT r.thread_id, r." + (v2 ? "run_id" : "turn_id") +
            " AS id, r." + (v2 ? "status" : "state") + " AS state, r.requested_at, r.completed_at FROM " +
            runs + " r JOIN " + prefix + "threads t ON r.thread_id=t.thread_id" +
            (active.length ? " WHERE " + active.map(k => "t." + k + " IS NULL").join(" AND ") : "") +
            " ORDER BY r.requested_at DESC, r." + (v2 ? "ordinal" : "row_id") + " DESC LIMIT 256").all();
        const out = new Map();
        for (const run of recent) {
            const id = run.thread_id;
            if (out.has(id)) continue;
            let state = { completed: "done", failed: "error", interrupted: "idle", cancelled: "idle",
                          rolled_back: "idle", running: "working", waiting: "working", starting: "working",
                          preparing: "working", queued: "working" }[run.state];
            out.set(id, null);
            if (!state) continue;
            const pending = q && state === "working" && q.all(id, run.requested_at).find(r =>
                ["user_input", "mcp-elicitation", "file-read", "file-change", "command", "permission"].includes(r.kind));
            if (pending) state = ["user_input", "mcp-elicitation"].includes(pending.kind) ? "question" : "permission";
            const timestamp = pending?.created_at || run.completed_at || run.requested_at;
            out.set(id, row("t3code", id, pending?.id || run.id || timestamp, state, timestamp));
        }
        return [...out.values()].filter(Boolean);
    } finally { db.close(); }
}

function opencode() {
    const dir = path.join(process.env.PANEBELL_STATE_DIR || path.join(home, ".local/state/panebell"), "opencode");
    const out = [];
    for (const file of list(dir)) {
        if (!file.isFile() || !/^[0-9a-f]{32}\.json$/.test(file.name)) continue;
        const name = path.join(dir, file.name);
        if (fs.statSync(name).size > 1024) continue;
        const { sid, state, event, stamp } = JSON.parse(fs.readFileSync(name, "utf8"));
        if (sid + ".json" === file.name && /^[0-9a-f]{32}$/.test(event) && Number.isFinite(stamp) &&
            ["question", "permission", "done", "error", "working", "idle"].includes(state)) {
            out.push({ agent: "opencode", sid, state, event, stamp });
        }
    }
    return out;
}

function snapshot(config) {
    const reply = { sampled: Date.now() / 1000, sources: {}, rows: [] };
    for (const [agent, collect] of Object.entries({ dsh, t3code, opencode })) {
        const since = config[agent];
        if (!Number.isFinite(since) || since <= 0) continue;
        try {
            const items = collect(since);
            reply.sources[agent] = items ? "ready" : "absent";
            for (const item of items || []) {
                if (item.stamp >= since && item.stamp <= reply.sampled + 30) reply.rows.push(item);
            }
        } catch { reply.sources[agent] = "unavailable"; }
    }
    reply.rows = reply.rows.sort((a, b) => b.stamp - a.stamp).slice(0, 128);
    return reply;
}

module.exports = { snapshot, dshState };
if (require.main === module) {
    const base = process.env.PANEBELL_STATE_DIR || path.join(home, ".local/state/panebell");
    const config = JSON.parse(fs.readFileSync(path.join(base, "app-sources.json"), "utf8"));
    process.stdout.write(JSON.stringify(snapshot(config)));
}
