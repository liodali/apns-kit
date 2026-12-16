import { describe, expect, test } from "bun:test";
import { ApnsClient, ClientClosedError, OverloadError, SimpleApnsPushNotification } from "../src";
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

// A stall server that tracks the peak number of simultaneously active streams.
// `waitReceived(n)` resolves once n requests have actually arrived, so the cap is
// observed deterministically rather than after a guessed delay.
async function peakServer() {
  let active = 0;
  let peak = 0;
  let received = 0;
  let resolveRelease!: () => void;
  const release = new Promise<void>((r) => {
    resolveRelease = r;
  });
  const targetWaiters: Array<{ n: number; r: () => void }> = [];
  const waitReceived = (n: number) =>
    new Promise<void>((r) => {
      if (received >= n) r();
      else targetWaiters.push({ n, r });
    });
  const { server, port } = await startServer({
    rawResponder: (stream, headers) => {
      active++;
      peak = Math.max(peak, active);
      received++;
      for (const w of targetWaiters.splice(0)) {
        if (received >= w.n) w.r();
        else targetWaiters.push(w);
      }
      void release.then(() => {
        active--;
        if (!stream.destroyed && !stream.closed) {
          stream.respond({ ":status": 200, "apns-id": String(headers["apns-id"] ?? "id") }, { endStream: true });
        }
      });
    },
  });
  return { server, port, waitReceived, release: () => resolveRelease(), peak: () => peak };
}

describe("TS peak admission and cleanup", () => {
  test("peak concurrent streams never exceed the cap under many requests", async () => {
    const { server, port, waitReceived, release, peak } = await peakServer();
    const client = new ApnsClient(clientOpts(port, { concurrentConnections: 1, maxConcurrentStreams: 2 }));
    const futures = Array.from({ length: 10 }, () => client.sendNotification(notif()));
    futures.forEach((f) => f.catch(() => {}));
    await waitReceived(2); // cap reached
    expect(peak()).toBeLessThanOrEqual(2);
    release();
    const results = await Promise.all(futures);
    expect(results.every((r) => r.accepted)).toBe(true);
    expect(peak()).toBeLessThanOrEqual(2);
    await client.close();
    await server.shutdown();
  });

  test("an all-full bounded queue rejects with overload", async () => {
    const { server, port, waitReceived, release } = await peakServer();
    const client = new ApnsClient(
      clientOpts(port, { concurrentConnections: 1, maxConcurrentStreams: 1, maxQueuedRequests: 1 }),
    );
    const recv = waitReceived(1);
    const first = client.sendNotification(notif());
    first.catch(() => {});
    await recv; // holds the only stream
    const second = client.sendNotification(notif()); // queued (maxQueued = 1)
    second.catch(() => {});
    await delay(30);
    const err = await client.sendNotification(notif()).catch((e) => e); // queue full
    expect(err).toBeInstanceOf(OverloadError);
    release();
    expect((await first).accepted).toBe(true);
    expect((await second).accepted).toBe(true);
    await client.close();
    await server.shutdown();
  });

  test("shutdown settles acquisitions still queued", async () => {
    const { server, port, waitReceived, release } = await peakServer();
    const client = new ApnsClient(clientOpts(port, { concurrentConnections: 1, maxConcurrentStreams: 1 }));
    const recv = waitReceived(1);
    const first = client.sendNotification(notif());
    first.catch(() => {});
    await recv; // holds the only stream
    const second = client.sendNotification(notif()); // queued
    const secondResult = second.then(
      () => "ok" as const,
      (e) => e,
    );
    await delay(30);
    const closing = client.close();
    const outcome = await secondResult;
    expect(outcome).toBeInstanceOf(ClientClosedError);
    release();
    await closing;
    await server.shutdown();
  });
});