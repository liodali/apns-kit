import { expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { resolve } from "node:path";

// Real subprocess integration: dashboard -> Bun TS backend -> mock APNs.
test("dashboard starts, proxies to, and stops its TypeScript backend", async () => {
    const root = resolve(import.meta.dir, "../../..");
    if (!existsSync(`${root}/js/test/fixtures/server.pem`)) {
        execFileSync(`${root}/scripts/generate-test-fixtures.sh`, { stdio: "inherit" });
    }
    const reserve = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response() });
    const backendPort = reserve.port;
    await reserve.stop(true);
    const child = Bun.spawn([process.execPath, "server.js"], {
        cwd: resolve(import.meta.dir, ".."),
        env: { ...process.env, PORT: "0", TYPESCRIPT_PORT: String(backendPort) },
        stdout: "pipe", stderr: "inherit",
    });
    const reader = child.stdout.getReader();
    let base;
    const post = async (path, body = {}) => {
        const response = await fetch(base + path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body), signal: AbortSignal.timeout(3000) });
        expect(response.ok).toBe(true);
        return response.json();
    };
    try {
        let output = "";
        while (!base) {
            const { done, value } = await reader.read();
            if (done) throw new Error("Dashboard exited before announcing its URL");
            output += new TextDecoder().decode(value);
            base = output.match(/http:\/\/127\.0\.0\.1:\d+/)?.[0];
        }
        const initial = await fetch(base + "/api/state").then(r => r.json());
        expect(initial.backends.typescript.port).toBe(backendPort);
        await post("/api/config", { mock: true, bindHost: "127.0.0.1", demoSecret: "dashboard-test", topic: "com.example.app" });
        await post("/api/backends/typescript/start");
        let ready = false;
        for (let i = 0; i < 50; i++) {
            const state = await fetch(base + "/api/state").then(r => r.json());
            if (state.backends.typescript.status === "running") { ready = true; break; }
            await Bun.sleep(100);
        }
        expect(ready).toBe(true);
        const registered = await post("/api/call", { lang: "typescript", method: "POST", path: "/v1/registrations", body: { kind: "device", token: "a".repeat(64) } });
        expect(registered.status).toBe(201);
        const sent = await post("/api/call", { lang: "typescript", method: "POST", path: "/v1/notifications", body: { registrationId: registered.json.id, title: "dashboard", body: "Bun TypeScript" } });
        expect(sent.json.accepted).toBe(true);
        const stopped = await post("/api/backends/typescript/stop");
        expect(stopped.backends.typescript.status).toBe("stopped");
    } finally {
        reader.releaseLock();
        child.kill("SIGTERM");
        await child.exited;
    }
}, 15000);
