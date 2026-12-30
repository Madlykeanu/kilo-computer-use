// VLM leg: capture a screenshot with the helper, send it to the local
// LM Studio model with the settings proven to work (enable_thinking false,
// max_tokens >= 800), and confirm the model returns visible content.
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const shot = join(process.env.TEMP, "cu-vlm-shot.png");
const out = join(process.env.TEMP, "cu-vlm-out.json");
const paramsFile = join(process.env.TEMP, "cu-vlm-params.json");
await new Promise((resolve, reject) => {
  const c = spawn("powershell.exe", ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", join(HERE, "helper.ps1"), "-Action", "get_screenshot",
    "-ParamsFile", paramsFile, "-OutFile", out, "-ShotFile", shot],
    { stdio: ["ignore", "inherit", "inherit"] });
  c.on("exit", resolve); c.on("error", reject);
});
const state = JSON.parse(readFileSync(out, "utf8"));
console.log("helper:", JSON.stringify(state));
const b64 = readFileSync(shot).toString("base64");
const res = await fetch("http://localhost:1234/v1/chat/completions", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({
    model: "muse-glimmer-1.5-30b-heretic-v2-i1",
    messages: [{ role: "user", content: [
      { type: "text", text: "Describe the desktop screenshot in one or two sentences. Name the visible windows and applications." },
      { type: "image_url", image_url: { url: `data:image/png;base64,${b64}` } }
    ]}],
    chat_template_kwargs: { enable_thinking: false },
    max_tokens: 1200,
    stream: false
  })
});
const json = await res.json();
const msg = json.choices?.[0]?.message;
console.log("finish_reason:", json.choices?.[0]?.finish_reason,
  "| content length:", (msg?.content || "").length,
  "| reasoning length:", (msg?.reasoning_content || "").length);
console.log("MODEL SAID:", (msg?.content || "(empty)").slice(0, 600));
