import http from "node:http";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
    ApnsClient,
    ApnsPayloadBuilder,
    ApnsSigningKey,
    AcceptAllPushNotificationHandlerFactory,
    DEVELOPMENT_APNS_HOST,
    PRODUCTION_APNS_HOST,
    LiveActivityEvent,
    LiveActivityPayloadBuilder,
    LiveActivityPushNotification,
    MockApnsServer,
    PushType,
    sanitizeTokenString,
} from "../../../../js/src/index.js";

const LANGUAGE = "javascript";
const VERSION = "0.1.0";

const sendJson = (res, status, obj) => {
    const body = JSON.stringify(obj);
    res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) });
    res.end(body);
};
const sendError = (res, status, code, message) => sendJson(res, status, { error: { code, message } });

function readBody(req, limit) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let size = 0;
        req.on("data", (chunk) => {
            size += chunk.length;
            if (size > limit) {
                reject(Object.assign(new Error("request body too large"), { statusCode: 413, code: "payload_too_large" }));
                req.pause();
                return;
            }
            chunks.push(chunk);
        });
        req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
        req.on("error", reject);
    });
}

const isHexToken = (t) => typeof t === "string" && /^[0-9a-fA-F]{64,}$/.test(t);

/** Maps an apns-kit transport/cancellation error to an HTTP status + machine code. */
function mapDeliveryError(err) {
    const name = err?.name || "";
    if (name === "RequestCancelledError" || name === "AcquireTimeoutError") {
        return { status: 504, code: "deadline_exceeded", message: "request deadline exceeded or cancelled" };
    }
    if (err?.deliveryUnknown) {
        return { status: 502, code: "delivery_unknown", message: "delivery outcome unknown; not retried" };
    }
    return { status: 502, code: "apns_unavailable", message: "APNs transport error" };
}

/**
 * Creates the demo notification server. `start()` binds the HTTP listener (and, in
 * mock mode, an in-process MockApnsServer); `stop()` shuts everything down cleanly.
 */
export function createDemoServer(config) {
    const registrations = new Map(); // id -> { kind, token, expiresAt }
    let apnsClient = null;
    let mockServer = null;
    let httpServer = null;

    const prune = () => {
        const now = Date.now();
        for (const [id, reg] of registrations) if (reg.expiresAt <= now) registrations.delete(id);
    };
    const getRegistration = (id) => {
        prune();
        return registrations.get(id) || null;
    };

    async function setupApns() {
        if (config.mock) {
            const fx = (name) => readFileSync(join(config.mockFixtures, name));
            mockServer = new MockApnsServer({
                serverCredentials: { cert: fx("server.pem"), key: fx("server.key") },
                handlerFactory: new AcceptAllPushNotificationHandlerFactory(),
            });
            const port = await mockServer.start(0, "127.0.0.1");
            apnsClient = new ApnsClient({
                host: "localhost",
                port,
                signingKey: ApnsSigningKey.loadFromPkcs8(fx("token-auth-private-key.p8"), "TEAMID1234", "KEYID56789"),
                trustedServerCertificates: fx("ca.pem"),
            });
        } else {
            if (!config.keyPath || !config.teamId || !config.keyId || !config.topic) {
                throw Object.assign(new Error("real mode requires APNS_KEY_PATH/KEY_ID/TEAM_ID/TOPIC"), { statusCode: 503, code: "not_configured" });
            }
            apnsClient = new ApnsClient({
                host: config.production ? PRODUCTION_APNS_HOST : DEVELOPMENT_APNS_HOST,
                signingKey: await ApnsSigningKey.loadFromPkcs8File(config.keyPath, config.teamId, config.keyId),
            });
        }
    }

    const requireAuth = (req, res) => {
        if (!config.demoSecret) {
            sendError(res, 503, "not_configured", "DEMO_SECRET is not configured");
            return false;
        }
        if (req.headers["authorization"] !== `Bearer ${config.demoSecret}`) {
            sendError(res, 401, "unauthorized", "missing or invalid demo access secret");
            return false;
        }
        return true;
    };

    const deliveryResult = (response) => ({
        accepted: response.accepted,
        apnsId: response.apnsId ?? null,
        ...(response.accepted ? {} : {
            rejectionReason: response.rejectionReason ?? null,
            tokenInvalidationTimestamp: response.tokenInvalidationTimestamp?.toISOString() ?? null,
        }),
    });

    async function handleSendAlert(req, res, body) {
        const { registrationId, title, body: alertBody, sound } = body || {};
        const reg = getRegistration(registrationId);
        if (!reg) return sendError(res, 404, "unknown_registration", "unknown or expired registration");
        if (reg.kind !== "device") return sendError(res, 400, "wrong_token_kind", "registration is not a device token");
        if (typeof title !== "string" || typeof alertBody !== "string") {
            return sendError(res, 400, "invalid_body", "title and body are required strings");
        }
        const builder = new ApnsPayloadBuilder().setAlertTitle(title).setAlertBody(alertBody);
        if (sound) builder.setSound(sound);
        try {
            const response = await apnsClient.sendNotification({
                token: reg.token, topic: config.topic, pushType: PushType.ALERT, payload: builder.build(),
            });
            sendJson(res, 200, deliveryResult(response));
        } catch (err) {
            const m = mapDeliveryError(err);
            sendError(res, m.status, m.code, m.message);
        }
    }

    async function handleActivity(req, res, id, ending, body) {
        const reg = getRegistration(id);
        if (!reg) return sendError(res, 404, "unknown_registration", "unknown or expired registration");
        if (reg.kind !== "activity") return sendError(res, 400, "wrong_token_kind", "registration is not an activity token");
        const { contentState, alert, staleDate, dismissalDate } = body || {};
        if (typeof contentState !== "object" || contentState === null) {
            return sendError(res, 400, "invalid_body", "contentState object is required");
        }
        const builder = new LiveActivityPayloadBuilder()
            .setEvent(ending ? LiveActivityEvent.END : LiveActivityEvent.UPDATE)
            .setContentState(contentState);
        if (alert?.title || alert?.body) builder.setAlert(alert);
        if (!ending && staleDate) builder.setStaleDate(new Date(staleDate));
        if (ending) builder.setDismissalDate(dismissalDate ? new Date(dismissalDate) : new Date(Date.now() + 3600_000));
        try {
            const response = await apnsClient.sendNotification(
                new LiveActivityPushNotification(reg.token, config.topic, builder.build()));
            sendJson(res, 200, deliveryResult(response));
        } catch (err) {
            const m = mapDeliveryError(err);
            sendError(res, m.status, m.code, m.message);
        }
    }

    async function route(req, res) {
        const url = new URL(req.url, "http://localhost");
        const path = url.pathname;
        try {
            if (req.method === "GET" && path === "/health") {
                prune();
                return sendJson(res, 200, { status: "ok", language: LANGUAGE, version: VERSION, mock: config.mock, registrations: registrations.size });
            }
            if (!requireAuth(req, res)) return;
            if (req.method === "GET" && path === "/v1/registrations") {
                prune();
                const list = [...registrations.entries()].map(([id, r]) => ({
                    id, kind: r.kind, tokenPrefix: r.token.slice(0, 10), expiresAt: new Date(r.expiresAt).toISOString(),
                }));
                return sendJson(res, 200, { registrations: list });
            }
            if (req.method === "POST" && path === "/v1/registrations") {
                const body = JSON.parse((await readBody(req, config.maxBodyBytes)) || "{}");
                const { kind, token } = body;
                if ((kind !== "device" && kind !== "activity") || !isHexToken(token)) {
                    return sendError(res, 400, "invalid_registration", "kind must be device|activity and token a hex string");
                }
                prune();
                if (registrations.size >= config.maxRegistrations) {
                    return sendError(res, 429, "registration_limit", "registration limit reached");
                }
                const id = randomUUID();
                const expiresAt = Date.now() + config.registrationTtlSeconds * 1000;
                registrations.set(id, { kind, token: sanitizeTokenString(token), expiresAt });
                return sendJson(res, 201, { id, kind, expiresAt: new Date(expiresAt).toISOString() });
            }
            const regMatch = path.match(/^\/v1\/registrations\/([^/]+)$/);
            if (req.method === "DELETE" && regMatch) {
                registrations.delete(regMatch[1]);
                res.writeHead(204); return res.end();
            }
            if (req.method === "POST" && path === "/v1/notifications") {
                const body = JSON.parse((await readBody(req, config.maxBodyBytes)) || "{}");
                return await handleSendAlert(req, res, body);
            }
            const actMatch = path.match(/^\/v1\/live-activities\/([^/]+)\/(updates|end)$/);
            if (req.method === "POST" && actMatch) {
                const body = JSON.parse((await readBody(req, config.maxBodyBytes)) || "{}");
                return await handleActivity(req, res, actMatch[1], actMatch[2] === "end", body);
            }
            sendError(res, 404, "not_found", "no such route");
        } catch (err) {
            if (err.statusCode) return sendError(res, err.statusCode, err.code || "invalid_body", err.message);
            if (err instanceof SyntaxError) return sendError(res, 400, "invalid_body", "malformed JSON body");
            sendError(res, 500, "internal", "internal server error");
        }
    }

    return {
        async start() {
            await setupApns();
            httpServer = http.createServer((req, res) => { route(req, res); });
            await new Promise((resolve, reject) => {
                httpServer.once("error", reject);
                httpServer.listen(config.port, config.host, () => { httpServer.off("error", reject); resolve(); });
            });
            return httpServer.address();
        },
        async stop() {
            if (httpServer) await new Promise((resolve) => httpServer.close(resolve));
            if (apnsClient) await apnsClient.close();
            if (mockServer) await mockServer.shutdown();
        },
        get registrationCount() { prune(); return registrations.size; },
    };
}
