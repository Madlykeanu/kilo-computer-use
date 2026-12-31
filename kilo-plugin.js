// Forward Kilo turn completion/cancellation to the local computer-use MCP
// server so its overlay follows the native turn lifecycle instead of lingering.
import { appendFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const TMP = process.env.TEMP || process.env.TMPDIR || ".";
const CACHE_DIR = join(TMP, "cache", "computer-use");
const SIGNAL_DIR = join(CACHE_DIR, "turn-ended");
const LOG_FILE = join(CACHE_DIR, "lifecycle.log");
const activeTurns = new Set();

function log(type, event) {
  if (process.env.COMPUTER_USE_DEBUG !== "1" && !existsSync(join(CACHE_DIR, "debug"))) return;
  try {
    mkdirSync(CACHE_DIR, { recursive: true });
    appendFileSync(LOG_FILE, JSON.stringify({
      time: new Date().toISOString(), source: "plugin", pid: process.pid, type,
      sessionID: event?.properties?.sessionID,
      reason: event?.properties?.reason,
      tool: event?.properties?.part?.tool
    }) + "\n");
  } catch {}
}

function signalTurnEnd(type, event) {
  log(type, event);
  try {
    mkdirSync(SIGNAL_DIR, { recursive: true });
    writeFileSync(join(SIGNAL_DIR, String(process.pid)), String(Date.now()));
  } catch {}
}

function isComputerUseTool(event) {
  const part = event?.properties?.part;
  return event?.type === "message.part.updated" && part?.type === "tool" &&
    (part.tool === "computer-use" || part.tool?.startsWith("computer-use_"));
}

export const ComputerUseTurnLifecycle = async () => {
  signalTurnEnd("ready");
  return {
    event: async ({ event }) => {
      const sessionID = event?.properties?.sessionID;
      if (event?.type === "session.turn.open" || isComputerUseTool(event)) {
        if (sessionID) activeTurns.add(sessionID);
        log(event.type, event);
        return;
      }
      if (event?.type === "session.turn.close" || event?.type === "session.idle" || event?.type === "session.deleted") {
        const wasActive = sessionID ? activeTurns.delete(sessionID) : false;
        log(event.type, event);
        if (wasActive && activeTurns.size === 0) signalTurnEnd("turn_end", event);
      }
    }
  };
};
