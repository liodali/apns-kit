import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  AcceptAllPushNotificationHandlerFactory, ApnsClient, ApnsError, ApnsPayloadBuilder, ApnsSigningKey,
  AcquireTimeoutError, DEVELOPMENT_APNS_HOST, PRODUCTION_APNS_HOST, LiveActivityEvent,
  LiveActivityPayloadBuilder, LiveActivityPushNotification, MockApnsServer, PushType,
  RequestCancelledError, StreamClosedBeforeReplyError, ResponseTooLargeError,
  type PushNotificationResponse,
} from "../../../../ts/src/index";
import type { Config } from "./config";

type JsonObject = Record<string, unknown>;
type Registration = { kind: "device" | "activity"; token: string; expiresAt: number };
class HttpError extends Error {
  constructor(readonly status: number, readonly code: string, message: string) { super(message); }
}
const json = (body: unknown, status = 200) => Response.json(body, { status });
const fail = (status: number, code: string, message: string) => json({ error: { code, message } }, status);
const object = (value: unknown): value is JsonObject => value !== null && typeof value === "object" && !Array.isArray(value);

async function readJson(req: Request, limit: number): Promise<JsonObject> {
  const chunks: Uint8Array[] = [];
  let size = 0;
  if (req.body) {
    const reader = req.body.getReader();
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > limit) {
          void reader.cancel().catch(() => {});
          throw new HttpError(413, "payload_too_large", "request body too large");
        }
        chunks.push(value);
      }
    } finally { reader.releaseLock(); }
  }
  let parsed: unknown;
  try { parsed = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"); }
  catch { throw new HttpError(400, "invalid_body", "malformed JSON body"); }
  if (!object(parsed)) throw new HttpError(400, "invalid_body", "JSON object required");
  return parsed;
}

function deliveryResult(response: PushNotificationResponse) {
  return {
    accepted: response.accepted, apnsId: response.apnsId,
    ...(!response.accepted ? {
      rejectionReason: response.rejectionReason,
      tokenInvalidationTimestamp: response.tokenInvalidationTimestamp?.toISOString() ?? null,
    } : {}),
  };
}

/** A Bun HTTP server using the TypeScript apns-kit library, not the JS backend. */
export function createDemoServer(config: Config) {
  const registrations = new Map<string, Registration>();
  let client: ApnsClient | undefined;
  let mock: MockApnsServer | undefined;
  let http: ReturnType<typeof Bun.serve> | undefined;
  const prune = () => {
    for (const [id, r] of registrations) if (r.expiresAt <= Date.now()) registrations.delete(id);
  };
  const registration = (id: unknown, kind: Registration["kind"]) => {
    prune();
    const r = typeof id === "string" ? registrations.get(id) : undefined;
    if (!r) throw new HttpError(404, "unknown_registration", "unknown or expired registration");
    if (r.kind !== kind) throw new HttpError(400, "wrong_token_kind", `registration is not a ${kind} token`);
    return r;
  };
  const date = (value: unknown): Date => {
    if (typeof value !== "string" || !Number.isFinite(Date.parse(value))) {
      throw new HttpError(400, "invalid_body", "date must be a valid ISO-8601 string");
    }
    return new Date(value);
  };

  async function route(req: Request): Promise<Response> {
    const path = new URL(req.url).pathname;
    if (req.method === "GET" && path === "/health") {
      prune();
      return json({ status: "ok", language: "typescript", version: "0.1.0", mock: config.mock, registrations: registrations.size });
    }
    if (!config.demoSecret) return fail(503, "not_configured", "DEMO_SECRET is not configured");
    if (req.headers.get("authorization") !== `Bearer ${config.demoSecret}`) return fail(401, "unauthorized", "missing or invalid demo access secret");
    if (req.method === "GET" && path === "/v1/registrations") {
      prune();
      return json({ registrations: [...registrations].map(([id, r]) => ({
        id, kind: r.kind, tokenPrefix: r.token.slice(0, 10), expiresAt: new Date(r.expiresAt).toISOString(),
      })) });
    }
    if (req.method === "POST" && path === "/v1/registrations") {
      const { kind, token } = await readJson(req, config.maxBodyBytes);
      if ((kind !== "device" && kind !== "activity") || typeof token !== "string" || !/^[0-9a-f]{64,}$/i.test(token)) {
        throw new HttpError(400, "invalid_registration", "kind must be device|activity and token a hex string");
      }
      prune();
      if (registrations.size >= config.maxRegistrations) return fail(429, "registration_limit", "registration limit reached");
      const id = crypto.randomUUID();
      const expiresAt = Date.now() + config.registrationTtlSeconds * 1000;
      registrations.set(id, { kind, token: token.toLowerCase(), expiresAt });
      return json({ id, kind, expiresAt: new Date(expiresAt).toISOString() }, 201);
    }
    const reg = path.match(/^\/v1\/registrations\/([^/]+)$/);
    if (req.method === "DELETE" && reg) {
      registrations.delete(reg[1]!);
      return new Response(null, { status: 204 });
    }
    if (req.method === "POST" && path === "/v1/notifications") {
      const body = await readJson(req, config.maxBodyBytes);
      const r = registration(body.registrationId, "device");
      if (typeof body.title !== "string" || typeof body.body !== "string" || (body.sound !== undefined && typeof body.sound !== "string")) {
        throw new HttpError(400, "invalid_body", "title/body must be strings; sound must be a string if supplied");
      }
      const payload = new ApnsPayloadBuilder().setAlertTitle(body.title).setAlertBody(body.body);
      if (body.sound) payload.setSound(body.sound as string);
      return json(deliveryResult(await client!.sendNotification({ token: r.token, topic: config.topic, pushType: PushType.ALERT, payload: payload.build() }, { signal: req.signal })));
    }
    const activity = path.match(/^\/v1\/live-activities\/([^/]+)\/(updates|end)$/);
    if (req.method === "POST" && activity) {
      const r = registration(activity[1], "activity");
      const body = await readJson(req, config.maxBodyBytes);
      if (!object(body.contentState)) throw new HttpError(400, "invalid_body", "contentState object is required");
      const ending = activity[2] === "end";
      const payload = new LiveActivityPayloadBuilder().setEvent(ending ? LiveActivityEvent.END : LiveActivityEvent.UPDATE).setContentState(body.contentState);
      if (body.alert !== undefined) {
        if (!object(body.alert) || (body.alert.title !== undefined && typeof body.alert.title !== "string") || (body.alert.body !== undefined && typeof body.alert.body !== "string") || (body.alert.sound !== undefined && typeof body.alert.sound !== "string")) {
          throw new HttpError(400, "invalid_body", "alert must contain string title/body/sound fields");
        }
        payload.setAlert(body.alert as { title?: string; body?: string; sound?: string });
      }
      if (!ending && body.staleDate !== undefined) payload.setStaleDate(date(body.staleDate));
      if (ending) payload.setDismissalDate(body.dismissalDate === undefined ? new Date(Date.now() + 3600000) : date(body.dismissalDate));
      return json(deliveryResult(await client!.sendNotification(new LiveActivityPushNotification(r.token, config.topic, payload.build()), { signal: req.signal })));
    }
    return fail(404, "not_found", "no such route");
  }

  async function stop() {
    try { await http?.stop(true); }
    finally { try { await client?.close(); } finally { await mock?.shutdown(); } }
  }
  return {
    async start() {
      try {
        const common = { gracefulShutdownTimeoutMs: 1000, connectionTimeoutMs: 5000 };
        if (config.mock) {
          const fixture = (name: string) => readFileSync(join(config.mockFixtures, name));
          mock = new MockApnsServer({ serverCredentials: { cert: fixture("server.pem"), key: fixture("server.key") }, handlerFactory: new AcceptAllPushNotificationHandlerFactory() });
          const port = await mock.start(0, "127.0.0.1");
          client = new ApnsClient({ ...common, host: "localhost", port, trustedServerCertificates: fixture("ca.pem"), signingKey: ApnsSigningKey.loadFromPkcs8(fixture("token-auth-private-key.p8"), "TEAMID1234", "KEYID56789") });
        } else {
          if (!config.keyPath || !config.keyId || !config.teamId || !config.topic) throw new Error("real mode requires APNS_KEY_PATH/KEY_ID/TEAM_ID/TOPIC");
          client = new ApnsClient({ ...common, host: config.production ? PRODUCTION_APNS_HOST : DEVELOPMENT_APNS_HOST, signingKey: await ApnsSigningKey.loadFromPkcs8File(config.keyPath, config.teamId, config.keyId) });
        }
        http = Bun.serve({
          hostname: config.host, port: config.port,
          // The streaming reader applies the configured limit and JSON error shape.
          maxRequestBodySize: Math.max(config.maxBodyBytes, 128 * 1024 * 1024),
          async fetch(req) {
            try { return await route(req); }
            catch (err) {
              if (err instanceof HttpError) return fail(err.status, err.code, err.message);
              if (err instanceof StreamClosedBeforeReplyError || err instanceof ResponseTooLargeError || (err instanceof RequestCancelledError && err.deliveryUnknown)) return fail(502, "delivery_unknown", "delivery outcome unknown; not retried");
              if (err instanceof RequestCancelledError || err instanceof AcquireTimeoutError) return fail(504, "deadline_exceeded", "request deadline exceeded or cancelled");
              if (err instanceof ApnsError) return fail(502, "apns_unavailable", "APNs transport error");
              return fail(500, "internal", "internal server error");
            }
          },
        });
        return { address: config.host, port: http.port };
      } catch (err) { await stop(); throw err; }
    },
    stop,
  };
}
