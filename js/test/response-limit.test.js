import { describe, expect, test } from "bun:test";
import { ResponseTooLargeError, SimpleApnsPushNotification } from "../src/index.js";
import { DEVICE_TOKEN, randomDeviceToken, startServer, tokenClient, TOPIC } from "./helpers.js";

// JS hardening parity: bound response memory and reset only the oversized stream,
// keeping the shared connection usable (matches Go/Dart/Rust).
describe("response body limit", () => {
    test("rejects an oversized reply body and reuses the connection", async () => {
        const { server, port } = await startServer();
        const client = tokenClient(port, { maxResponseBodySize: 5 });
        try {
            // An unregistered token yields a rejection body larger than 5 bytes.
            const oversized = new SimpleApnsPushNotification(
                randomDeviceToken(), TOPIC, '{"aps":{"alert":"hi"}}');
            await expect(client.sendNotification(oversized)).rejects.toBeInstanceOf(ResponseTooLargeError);

            // The shared connection survives the single-stream reset.
            const ok = new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
            const response = await client.sendNotification(ok);
            expect(response.accepted).toBe(true);
        } finally {
            await client.close();
            await server.shutdown();
        }
    });
});
