import { realpathSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export default async function paneBell() {
    const dir = dirname(realpathSync(fileURLToPath(import.meta.url)));
    const { observer } = await import(pathToFileURL(join(dir, "panebell-opencode.js")).href);
    const bridge = observer();
    return { event: ({ event }) => bridge.observe(event) };
}
