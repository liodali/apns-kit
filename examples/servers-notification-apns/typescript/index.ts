import { loadConfig } from "./src/config";
import { createDemoServer } from "./src/server";

const config = loadConfig();
const server = createDemoServer(config);
const address = await server.start();
console.log(`[typescript] Bun demo server on http://${address.address}:${address.port} (mock=${config.mock})`);
let closing = false;
async function shutdown() {
  if (closing) return;
  closing = true;
  try { await server.stop(); } catch { process.exitCode = 1; }
}
process.on("SIGINT", () => { void shutdown(); });
process.on("SIGTERM", () => { void shutdown(); });
