import { describe, expect, test } from "bun:test";
import { join } from "node:path";
import { ApnsClient, ApnsChannelManagementClient, RequestCancelledError, SimpleApnsPushNotification } from "../src/index.js";
import { DEVICE_TOKEN, fixture, signingKey, startServer, TOPIC } from "./helpers.js";

const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const notif = () => new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
const clientOpts = (port, extra = {}) => ({
    host: "localhost", port, signingKey, trustedServerCertificates: fixture("ca.pem"), ...extra,
});

// A mock whose responses stall until released, signalling each request's receipt.
async function stallServer() {
    const receiveWaiters = [];
    let resolveRelease;
    const release = new Promise((r) => { resolveRelease = r; });
    const nextReceived = () => new Promise((r) => receiveWaiters.push(r));
    const { server, port } = await startServer({
        rawResponder: (stream, headers) => {
            receiveWaiters.shift()?.();
            void release.then(() => {
                if (!stream.destroyed && !stream.closed) {
                    stream.respond({ ":status": 200, "apns-id": headers["apns-id"] ?? "id" }, { endStream: true });
                }
            });
        },
    });
    return { server, port, nextReceived, release: () => resolveRelease() };
}

describe("JS caller-driven cancellation", () => {
    test("an already-aborted signal fails before submission", async () => {
        const { server, port } = await startServer();
        const client = new ApnsClient(clientOpts(port));
        const controller = new AbortController();
        controller.abort();
        const err = await client.sendNotification(notif(), { signal: controller.signal }).catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(false);
        await client.close();
        await server.shutdown();
    });

    test("cancelling a submitted request resets the stream and reuses the connection", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const counts = { added: 0, removed: 0 };
        const client = new ApnsClient(clientOpts(port, {
            metricsListener: {
                handleConnectionAdded: () => counts.added++,
                handleConnectionRemoved: () => counts.removed++,
            },
        }));
        const controller = new AbortController();
        const recv = nextReceived();
        const pending = client.sendNotification(notif(), { signal: controller.signal });
        pending.catch(() => { });
        await recv; // submitted
        controller.abort();
        const err = await pending.catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(true);
        release();
        // The same connection survives the single-stream reset.
        expect((await client.sendNotification(notif())).accepted).toBe(true);
        expect(counts.added).toBe(1);
        expect(counts.removed).toBe(0);
        await client.close();
        await server.shutdown();
    });

    test("cancelling a queued acquisition (stream cap full) is not delivery-unknown", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const client = new ApnsClient(clientOpts(port, { maxConcurrentStreams: 1 }));
        const recv = nextReceived();
        const first = client.sendNotification(notif());
        first.catch(() => { });
        await recv; // first holds the only stream slot
        const controller = new AbortController();
        const second = client.sendNotification(notif(), { signal: controller.signal });
        second.catch(() => { });
        await delay(30); // second queues (connection saturated)
        controller.abort();
        const err = await second.catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(false);
        release();
        expect((await first).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });

    // Bun's HTTP/2 server cannot send RST_STREAM error codes, so the refusing
    // server runs under Node (like the existing refused-stream retry test).
    test.skipIf(Bun.which("node") === null)("refused first attempt then stalled retry uses the original signal", async () => {
        const child = Bun.spawn(["node", join(import.meta.dir, "support/refuse-stall-server.mjs"), join(import.meta.dir, "fixtures")], {
            stdin: "pipe", stdout: "pipe",
        });
        const decoder = new TextDecoder();
        const reader = child.stdout.getReader();
        let buffer = "";
        const nextLine = async () => {
            for (;;) {
                const nl = buffer.indexOf("\n");
                if (nl !== -1) {
                    const line = buffer.slice(0, nl);
                    buffer = buffer.slice(nl + 1);
                    return line;
                }
                const { value, done } = await reader.read();
                if (done)
                    throw new Error("server stdout closed");
                buffer += decoder.decode(value, { stream: true });
            }
        };
        let client;
        try {
            const port = Number((await nextLine()).trim());
            client = new ApnsClient(clientOpts(port));
            const controller = new AbortController();
            const pending = client.sendNotification(notif(), { signal: controller.signal });
            pending.catch(() => { });
            expect((await nextLine()).trim()).toBe("retry-received"); // retry submitted after refusal
            expect(controller.signal.aborted).toBe(false); // original signal survived the refusal
            // Controlled cancellation: abort only AFTER the retry is confirmed
            // submitted, so cold-setup time cannot race the assertion. The same
            // signal passed to the first attempt must still cancel the retry.
            controller.abort();
            const err = await pending.catch((e) => e);
            expect(err).toBeInstanceOf(RequestCancelledError);
            expect(err.deliveryUnknown).toBe(true);
        }
        finally {
            try { reader.releaseLock(); } catch { /* already released */ }
            child.stdin.end();
            child.kill();
            await client?.close();
            await child.exited;
        }
    });
});

describe("JS client-side stream admission cap", () => {
    test("a saturated connection spills to a second connection", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const counts = { added: 0 };
        const client = new ApnsClient(clientOpts(port, {
            concurrentConnections: 2,
            maxConcurrentStreams: 1,
            metricsListener: { handleConnectionAdded: () => counts.added++ },
        }));
        const r1 = nextReceived();
        const f1 = client.sendNotification(notif());
        f1.catch(() => { });
        await r1; // conn1 saturated
        const r2 = nextReceived();
        const f2 = client.sendNotification(notif());
        f2.catch(() => { });
        await r2; // conn2 used
        expect(counts.added).toBe(2);
        release();
        expect((await f1).accepted).toBe(true);
        expect((await f2).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });

    test("with one connection at the cap, the next request waits then succeeds", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const client = new ApnsClient(clientOpts(port, { concurrentConnections: 1, maxConcurrentStreams: 1 }));
        const r1 = nextReceived();
        const f1 = client.sendNotification(notif());
        f1.catch(() => { });
        await r1;
        let secondSettled = false;
        const f2 = client.sendNotification(notif());
        f2.then(() => { secondSettled = true; }, () => { secondSettled = true; });
        await delay(40);
        expect(secondSettled).toBe(false); // waits for capacity
        release();
        expect((await f1).accepted).toBe(true);
        expect((await f2).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });
});

describe("JS channel-management cancellation", () => {
    test("createChannel forwards the signal (pre- and post-submission)", async () => {
        let resolveReceived;
        const received = new Promise((r) => { resolveReceived = r; });
        const { server, port } = await startServer({
            rawResponder: (stream, headers) => {
                resolveReceived();
                // stall: never respond
            },
        });
        const client = new ApnsChannelManagementClient(clientOpts(port));
        // Pre-submission: an already-aborted signal fails before sending.
        const aborted = new AbortController();
        aborted.abort();
        const preErr = await client
            .createChannel("com.example.app", { messageStoragePolicy: 0, signal: aborted.signal })
            .catch((e) => e);
        expect(preErr).toBeInstanceOf(RequestCancelledError);
        expect(preErr.deliveryUnknown).toBe(false);
        // Post-submission: cancelling a submitted create resets the stream.
        const controller = new AbortController();
        const pending = client.createChannel("com.example.app", { messageStoragePolicy: 0, signal: controller.signal });
        pending.catch(() => { });
        await received;
        controller.abort();
        const postErr = await pending.catch((e) => e);
        expect(postErr).toBeInstanceOf(RequestCancelledError);
        expect(postErr.deliveryUnknown).toBe(true);
        await client.close();
        await server.shutdown();
    });
});

describe("JS broadcast and channel read/delete/list cancellation", () => {
    test("broadcast forwards the signal (pre- and post-submission)", async () => {
        let resolveReceived;
        const received = new Promise((r) => { resolveReceived = r; });
        const { server, port } = await startServer({ rawResponder: () => { resolveReceived(); } });
        const client = new ApnsClient(clientOpts(port));
        const broadcast = { bundleId: "com.example.app", channelId: "chan", payload: "{}" };
        const aborted = new AbortController();
        aborted.abort();
        const preErr = await client.sendBroadcastNotification(broadcast, { signal: aborted.signal }).catch((e) => e);
        expect(preErr).toBeInstanceOf(RequestCancelledError);
        expect(preErr.deliveryUnknown).toBe(false);
        const controller = new AbortController();
        const pending = client.sendBroadcastNotification(broadcast, { signal: controller.signal });
        pending.catch(() => { });
        await received;
        controller.abort();
        const postErr = await pending.catch((e) => e);
        expect(postErr).toBeInstanceOf(RequestCancelledError);
        expect(postErr.deliveryUnknown).toBe(true);
        await client.close();
        await server.shutdown();
    });

    test("channel read/delete/list forward an aborted signal", async () => {
        const { server, port } = await startServer();
        const client = new ApnsChannelManagementClient(clientOpts(port));
        const aborted = new AbortController();
        aborted.abort();
        const opts = { signal: aborted.signal };
        const ops = [
            () => client.readChannel("com.example.app", "chan", opts),
            () => client.deleteChannel("com.example.app", "chan", opts),
            () => client.listChannels("com.example.app", opts),
        ];
        for (const op of ops) {
            const err = await op().catch((e) => e);
            expect(err).toBeInstanceOf(RequestCancelledError);
            expect(err.deliveryUnknown).toBe(false);
        }
        await client.close();
        await server.shutdown();
    });
});
