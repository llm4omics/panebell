// OpenCode 2 server plugin. The v1 adapter calls the same reducer with the legacy event envelope.
import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const run = promisify(execFile);
const helper = resolve(dirname(realpathSync(fileURLToPath(import.meta.url))), "..", "panebell.py");
const digest = id => createHash("sha256").update(id).digest("hex").slice(0, 32);

function publish(session, state, event) {
    if (process.env.TMUX && /^%\d+$/.test(process.env.TMUX_PANE ?? "")) {
        const args = ["-B", helper, "signal", "opencode", session, state, event];
        return run("/usr/bin/python3", args, { timeout: 2500, maxBuffer: 4096 });
    }
    // Desktop/server sessions need no terminal and must never acquire a guessed jump target.
    const dir = join(process.env.PANEBELL_STATE_DIR || join(homedir(), ".local/state/panebell"), "opencode");
    const sid = digest(session);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const tmp = join(dir, "." + randomUUID());
    const data = { agent: "opencode", sid, event, state, stamp: Date.now() / 1000 };
    writeFileSync(tmp, JSON.stringify(data), { flag: "wx", mode: 0o600 });
    renameSync(tmp, join(dir, sid + ".json"));
}

export function observer() {
    const sessions = new Map();
    const children = new Set();
    let pending = Promise.resolve();
    let reported = false;
    function reportFailure() {
        if (!reported) console.warn("PaneBell could not record OpenCode activity. Check the local adapter.");
        reported = true;
    }
    function emit(id, s, state, token) {
        if (state === s.state && token === s.token) return pending;
        s.state = state;
        s.token = token;
        const event = digest(token || randomUUID());
        pending = pending.then(() => publish(id, state, event)).catch(reportFailure);
        return pending;
    }
    function observe(event) {
        const type = event?.type;
        const data = event?.data ?? event?.properties ?? {};
        const sessionInfo = type === "session.created" || type === "session.updated";
        if (!sessionInfo && !/^(?:session|form|permission|question)\./.test(type)) return pending;
        const id = data.sessionID ?? data.form?.sessionID ?? (sessionInfo ? data.info?.id : null);
        if (typeof id !== "string" || !id || id.length > 256) return pending;
        // message.updated.info.parentID points to a message in the same session.
        if (sessionInfo && (data.info?.parentID || data.parentID || data.parentSessionID)) children.add(id);
        if (children.has(id)) return pending;
        let s = sessions.get(id);
        if (!s) {
            s = { running: false, waits: new Map() };
            sessions.set(id, s);
        }
        const status = type === "session.status" ? data.status?.type : null;
        if (type === "session.execution.started" || status === "busy" || status === "retry") {
            if (!s.running) s.running = true;
        } else if (["form.created", "question.asked", "permission.asked"].includes(type)) {
            const request = data.form?.id ?? data.id ?? event.id;
            if (!request) return pending;
            s.running = true;
            s.waits.set(request, type === "permission.asked" ? "permission" : "question");
        } else if (["form.cancelled", "form.replied", "permission.replied", "question.replied", "question.rejected"].includes(type)) {
            if (!s.waits.delete(data.requestID ?? data.id)) return pending;
        } else if (["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
                    "session.error", "session.idle", "session.deleted", "session.archived"].includes(type) || status === "idle") {
            const failure = type === "session.execution.failed" || type === "session.error";
            const cancelled = type === "session.execution.interrupted" || data.error?.name === "MessageAbortedError"
                || type === "session.deleted" || type === "session.archived";
            if (!s.running && !failure && type !== "session.execution.succeeded") return pending;
            if (!s.running && ["done", "error", "idle"].includes(s.state)) return pending;
            s.running = false;
            s.waits.clear();
            return emit(id, s, cancelled ? "idle" : failure ? "error" : "done", event.id);
        } else {
            return pending;
        }
        const wait = s.waits.entries().next().value;
        return wait ? emit(id, s, wait[1], wait[0]) : emit(id, s, "working");
    }
    return {
        observe,
        close() {
            for (const [id, s] of sessions) if (s.running) emit(id, s, "idle");
            return pending;
        },
    };
}

export default {
    id: "panebell",
    setup(ctx) {
        const controller = new AbortController();
        const bridge = observer();
        const task = (async () => {
            for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
                if (controller.signal.aborted) break;
                bridge.observe(event);
            }
        })().catch(() => {
            if (!controller.signal.aborted) console.warn("PaneBell lost the OpenCode event stream.");
        });
        return async () => {
            controller.abort();
            await task;
            await bridge.close();
        };
    },
};
