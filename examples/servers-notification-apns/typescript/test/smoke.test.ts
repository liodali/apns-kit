import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { loadConfig, repoRoot } from "../src/config";
import { createDemoServer } from "../src/server";

const secret = "test-secret";
const token = "a".repeat(64);
let server: ReturnType<typeof createDemoServer>;
let base: string;
async function call(method: string, path: string, body?: unknown, auth = true) {
  const res = await fetch(base + path, {
    method, headers: { "Content-Type": "application/json", ...(auth ? { Authorization: `Bearer ${secret}` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: res.status, json: res.status === 204 ? null : await res.json() as any };
}
beforeAll(async () => {
  const fixtures = join(repoRoot, "js/test/fixtures");
  if (!existsSync(join(fixtures, "server.pem"))) execFileSync(join(repoRoot, "scripts/generate-test-fixtures.sh"), { stdio: "inherit" });
  server = createDemoServer(loadConfig({ APNS_MOCK: "1", DEMO_SECRET: secret, PORT: "0", APNS_TOPIC: "com.example.app", APNS_MOCK_FIXTURES: fixtures }));
  const addr = await server.start();
  base = `http://127.0.0.1:${addr.port}`;
});
afterAll(async () => { await server?.stop(); });

describe("Bun TypeScript demo contract", () => {
  test("health identifies the TypeScript backend; registration requires auth", async () => {
    const health = await call("GET", "/health", undefined, false);
    expect(health.status).toBe(200);
    expect(health.json.language).toBe("typescript");
    expect(health.json.mock).toBe(true);
    expect((await call("POST", "/v1/registrations", { kind: "device", token }, false)).status).toBe(401);
  });
  test("device alert, activity update/end, list, delete, and removed ID rejection", async () => {
    const device = await call("POST", "/v1/registrations", { kind: "device", token });
    expect(device.status).toBe(201);
    const alert = await call("POST", "/v1/notifications", { registrationId: device.json.id, title: "hello", body: "from Bun TS" });
    expect(alert.status).toBe(200);
    expect(alert.json.accepted).toBe(true);
    expect(alert.json.apnsId).toBeString();
    const activity = await call("POST", "/v1/registrations", { kind: "activity", token });
    expect(activity.status).toBe(201);
    for (const action of ["updates", "end"]) {
      const result = await call("POST", `/v1/live-activities/${activity.json.id}/${action}`, { contentState: { status: "On its way", progress: 0.5 } });
      expect(result.status).toBe(200);
      expect(result.json.accepted).toBe(true);
    }
    const list = await call("GET", "/v1/registrations");
    expect(list.json.registrations.some((r: any) => r.id === device.json.id)).toBe(true);
    expect(list.json.registrations.some((r: any) => "token" in r)).toBe(false);
    expect((await call("DELETE", `/v1/registrations/${device.json.id}`)).status).toBe(204);
    expect((await call("POST", "/v1/notifications", { registrationId: device.json.id, title: "t", body: "b" })).status).toBe(404);
  });
  test("rejects invalid tokens, wrong kinds, malformed shapes and dates", async () => {
    expect((await call("POST", "/v1/registrations", { kind: "bogus", token })).status).toBe(400);
    expect((await call("POST", "/v1/registrations", { kind: "device", token: "bad" })).status).toBe(400);
    expect((await call("POST", "/v1/registrations", null)).status).toBe(400);
    const device = await call("POST", "/v1/registrations", { kind: "device", token });
    expect((await call("POST", `/v1/live-activities/${device.json.id}/updates`, { contentState: {} })).json.error.code).toBe("wrong_token_kind");
    const activity = await call("POST", "/v1/registrations", { kind: "activity", token });
    expect((await call("POST", `/v1/live-activities/${activity.json.id}/updates`, { contentState: [] })).status).toBe(400);
    expect((await call("POST", `/v1/live-activities/${activity.json.id}/end`, { contentState: {}, dismissalDate: "bad" })).status).toBe(400);
  });
  test("limits body size with a JSON error", async () => {
    const result = await call("POST", "/v1/registrations", { kind: "device", token, padding: "x".repeat(70000) });
    expect(result.status).toBe(413);
    expect(result.json.error.code).toBe("payload_too_large");
  });
  test("rejects invalid numeric configuration", () => {
    expect(() => loadConfig({ PORT: "invalid" })).toThrow();
    expect(() => loadConfig({ MAX_BODY_BYTES: "0" })).toThrow();
  });
});
