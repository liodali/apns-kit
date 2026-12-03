import { describe, expect, test } from "bun:test";
import http2 from "node:http2";
import { ApnsClient, ResponseTooLargeError, SimpleApnsPushNotification } from "../src/index.js";
import { DEVICE_TOKEN, fixture, randomDeviceToken, signingKey, startServer, TOPIC } from "./helpers.js";

// JS hardening parity: bound response memory, reset only the oversized stream,
// and keep the shared connection usable (matches Go/Dart/Rust).
describe("response body limit", () => {
    test("rejects an oversized reply body and reuses the connection", async () => {
        const { server, port } = await startServer();
        const client = new ApnsClient({
            host: "localhost",
            port,
            signingKey,
            trustedServerCertificates: fixture("ca.pem"),
            maxResponseBodySize: 5,
        });
        try {
            const oversized = new SimpleApnsPushNotification(
                randomDeviceToken(), TOPIC, '{"aps":{"alert":"hi"}}');
            await expect(client.sendNotification(oversized)).rejects.toBeInstanceOf(ResponseTooLargeError);
            const ok = new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
            expect((await client.sendNotification(ok)).accepted).toBe(true);
        } finally {
            await client.close();
            await server.shutdown();
        }
    });

    test("resets only the oversized stream while the peer keeps sending, reusing the same connection", async () => {
        let streamCount = 0;
        let keepSending = null;
        let resetCode = null;
        let resolveReset;
        const resetSeen = new Promise((resolve) => { resolveReset = resolve; });

        const { server, port } = await startServer({
            rawResponder: (stream, headers) => {
                streamCount++;
                if (streamCount === 1) {
                    // Observe the client's RST_STREAM on this stream.
                    stream.on("close", () => {
                        resetCode = stream.rstCode;
                        resolveReset();
                    });
                    // Exceed the limit and KEEP sending without END_STREAM.
                    stream.respond({ ":status": 200 }, { endStream: false });
                    stream.write(Buffer.alloc(64));
                    keepSending = setInterval(() => {
                        if (stream.destroyed || stream.closed) {
                            clearInterval(keepSending);
                            return;
                        }
                        try {
                            stream.write(Buffer.alloc(64));
                        } catch {
                            clearInterval(keepSending);
                        }
                    }, 20);
                } else {
                    stream.respond({
                        ":status": 200,
                        "apns-id": headers["apns-id"] ?? "id",
                    }, { endStream: true });
                }
            },
        });

        const counts = { added: 0, removed: 0 };
        const client = new ApnsClient({
            host: "localhost",
            port,
            signingKey,
            trustedServerCertificates: fixture("ca.pem"),
            maxResponseBodySize: 5,
            metricsListener: {
                handleConnectionAdded: () => counts.added++,
                handleConnectionRemoved: () => counts.removed++,
            },
        });
        try {
            const oversized = new SimpleApnsPushNotification(
                randomDeviceToken(), TOPIC, '{"aps":{"alert":"hi"}}');
            await expect(client.sendNotification(oversized)).rejects.toBeInstanceOf(ResponseTooLargeError);

            // The oversized stream must be reset (RST_STREAM CANCEL), not left open.
            await resetSeen;
            expect(resetCode).toBe(http2.constants.NGHTTP2_CANCEL);
            clearInterval(keepSending);

            // The SAME connection survives and serves another request.
            const ok = new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
            expect((await client.sendNotification(ok)).accepted).toBe(true);
            expect(counts.added).toBe(1);
            expect(counts.removed).toBe(0);
            expect(streamCount).toBe(2);
        } finally {
            clearInterval(keepSending);
            await client.close();
            await server.shutdown();
        }
    });

    test("a non-positive limit falls back to the default", async () => {
        const { server, port } = await startServer();
        // maxResponseBodySize: 0 must not reject every reply; it uses the default.
        const client = new ApnsClient({
            host: "localhost",
            port,
            signingKey,
            trustedServerCertificates: fixture("ca.pem"),
            maxResponseBodySize: 0,
        });
        try {
            const ok = new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
            expect((await client.sendNotification(ok)).accepted).toBe(true);
        } finally {
            await client.close();
            await server.shutdown();
        }
    });
});
