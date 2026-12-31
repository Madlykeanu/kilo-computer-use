// Forward Kilo session completion/cancellation to the local computer-use MCP
// server so its overlay follows the native turn lifecycle instead of lingering.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const TURN_END_EVENTS = new Set(["session.idle", "session.error", "session.deleted"]);

function signalTurnEnd() {
  try {
    const tmp = process.env.TEMP || process.env.TMPDIR || ".";
    const dir = join(tmp, "cache", "computer-use", "turn-ended");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, String(process.pid)), String(Date.now()));
  } catch {}
}

export const ComputerUseTurnLifecycle = async () => ({
  event: async ({ event }) => {
    if (TURN_END_EVENTS.has(event?.type)) signalTurnEnd();
  }
});
