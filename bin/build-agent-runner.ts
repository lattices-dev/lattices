import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

const destination = process.argv[2];
if (!destination) throw new Error("Usage: build-agent-runner.ts <output.mjs>");
const output = resolve(destination);
const cwd = resolve(import.meta.dir, "../packages/npm/agent-runner");
mkdirSync(dirname(output), { recursive: true });
execFileSync(process.execPath, ["install", "--frozen-lockfile", "--ignore-scripts"], { cwd, stdio: "inherit" });
execFileSync(process.execPath, ["build", "--target=bun", "bin/agent-runner.mjs", "--outfile", output], {
  cwd, stdio: "inherit",
});
const adapterLicense = readFileSync(resolve(cwd, "node_modules/@openscout/agent-sessions/LICENSE"), "utf8");
writeFileSync(resolve(dirname(output), "agent-runner.LICENSE.txt"),
  "Includes @openscout/agent-sessions, modified to preserve configured Scout MCP transports.\n" + adapterLicense);
const probe = execFileSync(process.execPath, [output], {
  cwd: dirname(output),
  env: { ...process.env, BUN_INSTALL_AUTO: "disable" },
  input: '{"id":1,"op":"ping"}\n',
  encoding: "utf8",
  timeout: 10_000,
});
const reply = JSON.parse(probe);
if (reply.id !== 1 || reply.op !== "ping" || reply.ok !== true) {
  throw new Error("Packaged agent runner failed its startup check");
}
