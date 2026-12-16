import { describe, expect, test } from "bun:test";
import { join } from "node:path";
import http2 from "node:http2";
import {
  ApnsClient,
  ApnsChannelManagementClient,
  RequestCancelledError,
  SimpleApnsPushNotification,
  type ApnsClientMetricsListener,
} from "../src";
import { DEVICE_TOKEN, fixture, signingKey, startServer, TOPIC } from "./helpers";

const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));
const notif = () => new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
const clientOpts = (port: number, extra: Record<string, unknown> = {}) => ({
  host: "localhost",
  port,
  signingKey,
  trustedServerCertificates: fixture("ca.pem"),
  ...extra,
});

// A mock whose responses stall until released, signalling each request's receipt.
// `nextReceived()` resolves only when the server has actually received a request,
// so tests synchronize on submission deterministically instead of guessing a delay.
async function stallServer() {
  const receiveWaiters: Array<() => void> = [];
  let resolveRelease!: () => void;
  const release = new Promise<void>((r) => {
    resolveRelease = r;
  });
  const nextReceived = () => new Promise<void>((r) => receiveWaiters.push(r));
  const { server, port } = await startServer({
    rawResponder: (stream, headers) => {
      receiveWaiters.shift()?.();
      void release.then(() => {
        if (!stream.destroyed && !stream.closed) {
          stream.respond({ ":status": 200, "apns-id": String(headers["apns-id"] ?? "id") }, { endStream: true });
        }
      });
    },
  });
  return { server, port, nextReceived, release: () => resolveRelease() };
}

// A stall server for channel-management requests: it signals receipt, observes the client's
// RST_STREAM CANCEL, and (on release) answers with channel-appropriate replies.
async function channelStallServer() {
  let received = 0;
  let resetCode: number | null | undefined = null;
  let resolveRelease!: () => void;
  let resolveReset!: () => void;
  const release = new Promise<void>((r) => {
    resolveRelease = r;
  });
  const resetSeen = new Promise<void>((r) => {
    resolveReset = r;
  });
  const receiveWaiters: Array<() => void> = [];
  const nextReceived = () => new Promise<void>((r) => receiveWaiters.push(r));
  const { server, port } = await startServer({
    rawResponder: (stream, headers) => {
      received++;
      receiveWaiters.shift()?.();
      stream.on("close", () => {
        if (stream.rstCode === http2.constants.NGHTTP2_CANCEL) {
          resetCode = stream.rstCode;
          resolveReset();
        }
      });
      void release.then(() => {
        if (stream.destroyed || stream.closed) return;
        const method = headers[":method"];
        if (method === "POST") {
          stream.respond(
            { ":status": 201, "apns-channel-id": "chan", "apns-request-id": String(headers["apns-request-id"] ?? "req") },
            { endStream: true },
          );
        } else if (method === "DELETE") {
          stream.respond({ ":status": 204 }, { endStream: true });
        } else {
          stream.respond({ ":status": 200 });
          stream.end(JSON.stringify({ "message-storage-policy": 0, "push-type": "liveactivity", channels: [] }));
        }
      });
    },
  });
  return {
    server,
    port,
    nextReceived,
    release: () => resolveRelease(),
    received: () => received,
    resetSeen,
    resetCode: () => resetCode,
  };
}

describe("TS caller-driven cancellation", () => {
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
    const metrics: ApnsClientMetricsListener = {
      handleConnectionAdded: () => counts.added++,
      handleConnectionRemoved: () => counts.removed++,
    };
    const client = new ApnsClient(clientOpts(port, { metricsListener: metrics }));
    const controller = new AbortController();
    const recv = nextReceived();
    const pending = client.sendNotification(notif(), { signal: controller.signal });
    pending.catch(() => {});
    await recv; // deterministically submitted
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
    first.catch(() => {});
    await recv; // first holds the only stream slot
    const controller = new AbortController();
    const second = client.sendNotification(notif(), { signal: controller.signal });
    second.catch(() => {});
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
    const child = Bun.spawn(
      ["node", join(import.meta.dir, "support/refuse-stall-server.mjs"), join(import.meta.dir, "fixtures")],
      { stdin: "pipe", stdout: "pipe" },
    );
    const decoder = new TextDecoder();
    const reader = child.stdout.getReader();
    let buffer = "";
    const nextLine = async (): Promise<string> => {
      for (;;) {
        const nl = buffer.indexOf("\n");
        if (nl !== -1) {
          const line = buffer.slice(0, nl);
          buffer = buffer.slice(nl + 1);
          return line;
        }
        const { value, done } = await reader.read();
        if (done) throw new Error("server stdout closed");
        buffer += decoder.decode(value, { stream: true });
      }
    };
    let client: ApnsClient | undefined;
    try {
      const port = Number((await nextLine()).trim());
      client = new ApnsClient(clientOpts(port));
      const controller = new AbortController();
      const pending = client.sendNotification(notif(), { signal: controller.signal });
      pending.catch(() => {});
      expect((await nextLine()).trim()).toBe("retry-received"); // retry submitted after refusal
      expect(controller.signal.aborted).toBe(false); // original signal survived the refusal
      // Controlled cancellation: abort only AFTER the retry is confirmed submitted,
      // so cold-setup time cannot race the assertion. The same signal passed to the
      // first attempt must still cancel the retry.
      controller.abort();
      const err = await pending.catch((e) => e);
      expect(err).toBeInstanceOf(RequestCancelledError);
      expect(err.deliveryUnknown).toBe(true);
    } finally {
      try {
        reader.releaseLock();
      } catch {
        /* already released */
      }
      child.stdin.end();
      child.kill();
      await client?.close();
      await child.exited;
    }
  });
});

describe("TS client-side stream admission cap", () => {
  test("a saturated connection spills to a second connection", async () => {
    const { server, port, nextReceived, release } = await stallServer();
    const counts = { added: 0 };
    const client = new ApnsClient(
      clientOpts(port, {
        concurrentConnections: 2,
        maxConcurrentStreams: 1,
        metricsListener: { handleConnectionAdded: () => counts.added++ } as ApnsClientMetricsListener,
      }),
    );
    const r1 = nextReceived();
    const f1 = client.sendNotification(notif());
    f1.catch(() => {});
    await r1; // conn1 saturated
    const r2 = nextReceived();
    const f2 = client.sendNotification(notif());
    f2.catch(() => {});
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
    f1.catch(() => {});
    await r1;
    let secondSettled = false;
    const f2 = client.sendNotification(notif());
    f2.then(
      () => {
        secondSettled = true;
      },
      () => {
        secondSettled = true;
      },
    );
    await delay(40);
    expect(secondSettled).toBe(false); // waits for capacity
    release();
    expect((await f1).accepted).toBe(true);
    expect((await f2).accepted).toBe(true);
    await client.close();
    await server.shutdown();
  });
});

describe("TS channel-management cancellation", () => {
  test("createChannel forwards the signal (pre- and post-submission)", async () => {
    let resolveReceived!: () => void;
    const received = new Promise<void>((r) => {
      resolveReceived = r;
    });
    const { server, port } = await startServer({
      rawResponder: () => {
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
    pending.catch(() => {});
    await received;
    controller.abort();
    const postErr = await pending.catch((e) => e);
    expect(postErr).toBeInstanceOf(RequestCancelledError);
    expect(postErr.deliveryUnknown).toBe(true);
    await client.close();
    await server.shutdown();
  });

  test("cancelling a queued channel operation (stream cap full) is not delivery-unknown", async () => {
    const { server, port, nextReceived, release, received } = await channelStallServer();
    const client = new ApnsChannelManagementClient(clientOpts(port, { maxConcurrentStreams: 1 }));
    const recv = nextReceived();
    const first = client.createChannel("com.example.app", { messageStoragePolicy: 0 });
    first.catch(() => {});
    await recv; // first holds the only stream slot
    const controller = new AbortController();
    const second = client.readChannel("com.example.app", "chan", { signal: controller.signal });
    second.catch(() => {});
    for (let i = 0; i < 8; i++) await new Promise((r) => setImmediate(r));
    expect(received()).toBe(1); // second queued, not submitted
    controller.abort();
    const err = await second.catch((e) => e);
    expect(err).toBeInstanceOf(RequestCancelledError);
    expect(err.deliveryUnknown).toBe(false);
    release();
    expect((await first).channelId).toBe("chan");
    await client.close();
    await server.shutdown();
  });

  test("cancelling a submitted channel operation resets only its stream and reuses the connection", async () => {
    const { server, port, nextReceived, release, received, resetSeen, resetCode } = await channelStallServer();
    const counts = { added: 0, removed: 0 };
    const client = new ApnsChannelManagementClient(
      clientOpts(port, {
        metricsListener: {
          handleConnectionAdded: () => counts.added++,
          handleConnectionRemoved: () => counts.removed++,
        } as ApnsClientMetricsListener,
      }),
    );
    const controller = new AbortController();
    const recv = nextReceived();
    const pending = client.createChannel("com.example.app", { messageStoragePolicy: 0, signal: controller.signal });
    pending.catch(() => {});
    await recv; // submitted
    controller.abort();
    const err = await pending.catch((e) => e);
    expect(err).toBeInstanceOf(RequestCancelledError);
    expect(err.deliveryUnknown).toBe(true);
    // The cancelled stream must be reset (RST_STREAM CANCEL), not left open.
    await resetSeen;
    expect(resetCode()).toBe(http2.constants.NGHTTP2_CANCEL);
    release();
    // The SAME connection survives and serves another channel operation.
    const created = await client.createChannel("com.example.app", { messageStoragePolicy: 0 });
    expect(created.channelId).toBe("chan");
    expect(counts.added).toBe(1);
    expect(counts.removed).toBe(0);
    expect(received()).toBe(2);
    await client.close();
    await server.shutdown();
  });
});

describe("TS broadcast and channel read/delete/list cancellation", () => {
  test("broadcast forwards the signal (pre- and post-submission)", async () => {
    let resolveReceived!: () => void;
    const received = new Promise<void>((r) => {
      resolveReceived = r;
    });
    const { server, port } = await startServer({
      rawResponder: () => {
        resolveReceived();
      },
    });
    const client = new ApnsClient(clientOpts(port));
    const broadcast = { bundleId: "com.example.app", channelId: "chan", payload: "{}" };
    const aborted = new AbortController();
    aborted.abort();
    const preErr = await client.sendBroadcastNotification(broadcast, { signal: aborted.signal }).catch((e) => e);
    expect(preErr).toBeInstanceOf(RequestCancelledError);
    expect(preErr.deliveryUnknown).toBe(false);
    const controller = new AbortController();
    const pending = client.sendBroadcastNotification(broadcast, { signal: controller.signal });
    pending.catch(() => {});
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