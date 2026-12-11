import { resolve, join } from "node:path";

export const repoRoot = resolve(import.meta.dir, "../../../..");
export interface Config {
  host: string; port: number; demoSecret: string; mock: boolean; mockFixtures: string;
  keyPath: string; keyId: string; teamId: string; topic: string; production: boolean;
  maxBodyBytes: number; registrationTtlSeconds: number; maxRegistrations: number;
}

export function loadConfig(env: Record<string, string | undefined> = process.env): Config {
  const integer = (name: string, fallback: number, min = 1, max = Number.MAX_SAFE_INTEGER) => {
    if (env[name] === undefined || env[name] === "") return fallback;
    const n = Number(env[name]);
    if (!Number.isSafeInteger(n) || n < min || n > max) throw new Error(`Invalid ${name}`);
    return n;
  };
  return {
    host: env.HOST || "127.0.0.1", port: integer("PORT", 8080, 0, 65535),
    demoSecret: env.DEMO_SECRET || "", mock: env.APNS_MOCK === "1",
    mockFixtures: env.APNS_MOCK_FIXTURES || join(repoRoot, "js/test/fixtures"),
    keyPath: env.APNS_KEY_PATH || "", keyId: env.APNS_KEY_ID || "", teamId: env.APNS_TEAM_ID || "",
    topic: env.APNS_TOPIC || "", production: env.APNS_PRODUCTION === "1",
    maxBodyBytes: integer("MAX_BODY_BYTES", 65536),
    registrationTtlSeconds: integer("REGISTRATION_TTL_SECONDS", 3600, 1, 2147483),
    maxRegistrations: integer("MAX_REGISTRATIONS", 1000),
  };
}
