import { loadConfig } from "./src/config.js";
import { createDemoServer } from "./src/server.js";

const config = loadConfig();
const server = createDemoServer(config);
const addr = await server.start();
console.log(`[javascript] apns-kit demo server on http://${addr.address}:${addr.port} (mock=${config.mock})`);

let shuttingDown = false;
const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    await server.stop();
    process.exit(0);
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
