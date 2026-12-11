// Admin dashboard (Bun): runs the five demo backends and drives the shared
// contract (register / alert / Live Activity update+end) for testing.
// Run: bun server.js  → http://127.0.0.1:9000
const here = import.meta.dir;
const serversRoot = `${here}/../servers-notification-apns`;
const PORT = Number(process.env.PORT || 9000);

const BACKENDS = {
    javascript: { dir: `${serversRoot}/javascript`, cmd: ["bun", "index.js"], port: 8081 },
    dart: { dir: `${serversRoot}/dart`, cmd: ["dart", "run", "bin/server.dart"], port: 8082 },
    go: { dir: `${serversRoot}/go`, cmd: ["go", "run", "."], port: 8083 },
    rust: { dir: `${serversRoot}/rust`, cmd: ["cargo", "run"], port: 8084 },
    typescript: { dir: `${serversRoot}/typescript`, cmd: ["bun", "index.ts"], port: Number(process.env.TYPESCRIPT_PORT || 8085) },
};

const config = {
    demoSecret: "dev-secret",
    mock: true,
    bindHost: "0.0.0.0",
    topic: "com.adetify.notificationdemo",
    keyPath: `${here}/../utils/AuthKey_SBX38USYP8.p8`,
    keyId: "SBX38USYP8",
    teamId: "47TCTNRU75",
    production: false,
};

const procs = {}; // lang -> { proc, port, status, logs }

function backendEnv() {
    return {
        ...process.env,
        HOST: config.bindHost,
        DEMO_SECRET: config.demoSecret,
        APNS_MOCK: config.mock ? "1" : "0",
        APNS_TOPIC: config.topic,
        APNS_KEY_PATH: config.keyPath,
        APNS_KEY_ID: config.keyId,
        APNS_TEAM_ID: config.teamId,
        APNS_PRODUCTION: config.production ? "1" : "0",
    };
}

async function healthy(port) {
    try {
        const res = await fetch(`http://127.0.0.1:${port}/health`, { signal: AbortSignal.timeout(1500) });
        return res.status === 200;
    } catch { return false; }
}

// Pump a subprocess stream into the rolling log buffer.
async function pump(stream, entry) {
    if (!stream) return;
    const reader = stream.getReader();
    const decoder = new TextDecoder();
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        entry.logs.push(decoder.decode(value));
        if (entry.logs.length > 100) entry.logs.shift();
    }
}

async function startBackend(lang) {
    const b = BACKENDS[lang];
    if (!b) return null;
    if (procs[lang]?.status === "running" || procs[lang]?.status === "starting") return procs[lang];
    const proc = Bun.spawn(b.cmd, {
        cwd: b.dir,
        env: { ...backendEnv(), PORT: String(b.port) },
        stdout: "pipe",
        stderr: "pipe",
    });
    const entry = { proc, port: b.port, status: "starting", logs: [] };
    procs[lang] = entry;
    pump(proc.stdout, entry);
    pump(proc.stderr, entry);
    proc.exited.then((code) => { entry.status = "stopped"; entry.exitCode = code; });
    // Poll until healthy (Rust/Go compile on first run).
    (async () => {
        for (let i = 0; i < 120; i++) {
            if (entry.status === "stopped") return;
            if (await healthy(b.port)) { entry.status = "running"; return; }
            await Bun.sleep(1000);
        }
        if (entry.status === "starting") entry.status = "timeout";
    })();
    return entry;
}

function stopBackend(lang) {
    const entry = procs[lang];
    if (entry?.proc) { entry.proc.kill(); entry.status = "stopped"; }
}

function state() {
    const backends = {};
    for (const lang of Object.keys(BACKENDS)) {
        const e = procs[lang];
        backends[lang] = { port: BACKENDS[lang].port, status: e?.status ?? "stopped", logs: e?.logs?.slice(-15) ?? [] };
    }
    return { config, backends };
}

async function proxyCall({ lang, method, path, body }) {
    const b = BACKENDS[lang];
    if (!b) return { status: 400, json: { error: { code: "bad_backend", message: "unknown backend" } } };
    const headers = { "Content-Type": "application/json", "Authorization": `Bearer ${config.demoSecret}` };
    try {
        const res = await fetch(`http://127.0.0.1:${b.port}${path}`, {
            method, headers, body: body === undefined ? undefined : JSON.stringify(body),
            signal: AbortSignal.timeout(15000),
        });
        const text = await res.text();
        return { status: res.status, json: text ? JSON.parse(text) : null };
    } catch (e) {
        return { status: 502, json: { error: { code: "backend_unreachable", message: String(e?.message || e) } } };
    }
}

const server = Bun.serve({
    port: PORT,
    hostname: "127.0.0.1",
    routes: {
        "/": Bun.file(`${here}/public/index.html`),
        "/index.html": Bun.file(`${here}/public/index.html`),
        "/api/state": { GET: () => Response.json(state()) },
        "/api/config": {
            POST: async (req) => { Object.assign(config, await req.json()); return Response.json(state()); },
        },
        "/api/backends/:lang/start": {
            POST: async (req) => { await startBackend(req.params.lang); return Response.json(state()); },
        },
        "/api/backends/:lang/stop": {
            POST: (req) => { stopBackend(req.params.lang); return Response.json(state()); },
        },
        "/api/call": {
            POST: async (req) => Response.json(await proxyCall(await req.json())),
        },
        "/api/*": Response.json({ error: { code: "not_found", message: "no such route" } }, { status: 404 }),
    },
    fetch() { return new Response("Not found", { status: 404 }); },
});

console.log(`[admin] dashboard on ${server.url}`);
const shutdown = () => { for (const lang of Object.keys(procs)) stopBackend(lang); server.stop(true); process.exit(0); };
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
