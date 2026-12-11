import { fileURLToPath } from "node:url";
import { dirname, join, resolve } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
// Repo root is four levels up from examples/servers-notification-apns/javascript/src.
export const repoRoot = resolve(here, "../../../..");

const int = (value, fallback) => {
    const n = Number.parseInt(value ?? "", 10);
    return Number.isFinite(n) && n >= 0 ? n : fallback;
};

/** Loads server configuration from environment variables (see contract/README.md). */
export function loadConfig(env = process.env) {
    const mock = env["APNS_MOCK"] === "1";
    return {
        host: env["HOST"] || "127.0.0.1",
        port: int(env["PORT"], 8080),
        demoSecret: env["DEMO_SECRET"] || "",
        mock,
        mockFixtures: env["APNS_MOCK_FIXTURES"] || join(repoRoot, "js/test/fixtures"),
        keyPath: env["APNS_KEY_PATH"] || "",
        keyId: env["APNS_KEY_ID"] || "",
        teamId: env["APNS_TEAM_ID"] || "",
        topic: env["APNS_TOPIC"] || "",
        production: env["APNS_PRODUCTION"] === "1",
        maxBodyBytes: int(env["MAX_BODY_BYTES"], 65536),
        registrationTtlSeconds: int(env["REGISTRATION_TTL_SECONDS"], 3600),
        maxRegistrations: int(env["MAX_REGISTRATIONS"], 1000),
    };
}
