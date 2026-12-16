// Pi extension for interactive tmux sessions. No prompts, answers or tool inputs leave Pi.
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { realpathSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const helper = resolve(dirname(realpathSync(fileURLToPath(import.meta.url))), "..", "panebell.py");

export default function paneBell(pi) {
    if (!process.env.TMUX || !/^%\d+$/.test(process.env.TMUX_PANE ?? "")) return;
    let pending = Promise.resolve();
    let running = false;
    let result = "idle";
    let warned = false;

    function report(ctx, state) {
        if (ctx.mode !== "tui") return;
        const session = ctx.sessionManager.getSessionId();
        const args = ["-B", helper, "signal", "pi", session, state, randomUUID()];
        // UI callbacks can overlap. Keep order without stalling the dialog or deciding for the user.
        pending = pending.then(() => execute("/usr/bin/python3", args, {
            timeout: 2500, maxBuffer: 8192,
        })).catch(() => {
            if (!warned && ctx.hasUI && state !== "closed") {
                warned = true;
                ctx.ui.notify("PaneBell could not send terminal status. Check the host installation.", "warning");
            }
        });
        return pending;
    }

    pi.on("session_start", (_event, ctx) => report(ctx, "ready"));
    pi.on("agent_start", (_event, ctx) => {
        running = true;
        result = "idle";
        return report(ctx, "working");
    });
    pi.on("ui_prompt_start", (event, ctx) => {
        report(ctx, event.kind === "confirm" ? "permission" : "question");
    });
    pi.on("ui_prompt_end", (_event, ctx) => {
        report(ctx, running ? "working" : "idle");
    });
    pi.on("agent_before_settle", ({ outcome }) => {
        result = outcome === "completed" ? "done" : outcome === "error" ? "error" : "idle";
    });
    // Only the settled event accounts for retries, compaction and queued follow-ups.
    pi.on("agent_settled", (event, ctx) => {
        if (!running) return;
        running = false;
        return report(ctx, event.aborted ? "idle" : result);
    });
    pi.on("session_shutdown", (_event, ctx) => report(ctx, "closed"));
}
