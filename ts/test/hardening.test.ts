import { describe, expect, test } from "bun:test";
import { randomUUID } from "node:crypto";
import { ApnsClient, AcquireTimeoutError, OverloadError, RequestCancelledError, ResponseTooLargeError } from "../src";
import { ApnsConnectionPool } from "../src/pool";
import type { ApnsConnection } from "../src/connection";
import { DEVICE_TOKEN, fixture, notification, signingKey, startServer, tokenClient } from "./helpers";

const base = () => ({ host: "localhost", signingKey, trustedServerCertificates: fixture("ca.pem") });
const build = (overrides: Record<string, unknown>) => new ApnsClient({ ...base(), ...overrides });

describe("numeric option validation (hardening parity)", () => {
  test("port must be an integer in 1..65535", () => {
    for (const port of [0, -1, 65536, 1.5, "443", NaN]) {
      expect(() => build({ port })).toThrow(RangeError);
    }
    for (const port of [1, 443, 2197, 65535]) void build({ port }).close();
  });

  test("maxQueuedRequests must be a non-negative integer", () => {
    for (const maxQueuedRequests of [-1, 1.5, "3", NaN]) {
      expect(() => build({ maxQueuedRequests })).toThrow(RangeError);
    }
    for (const maxQueuedRequests of [0, 5]) void build({ maxQueuedRequests }).close();
  });

  test("duration options must be non-negative finite numbers", () => {
    for (const name of ["acquireTimeoutMs", "connectionTimeoutMs", "closeAfterIdleMs", "gracefulShutdownTimeoutMs"]) {
      for (const bad of [-1, NaN, Infinity, "100"]) {
        expect(() => build({ [name]: bad })).toThrow(RangeError);
      }
      void build({ [name]: 0 }).close();
    }
  });

  test("timer durations accept the maximum and reject overflow", () => {
    const MAX_TIMER_MS = 2147483647;
    for (const name of ["acquireTimeoutMs", "connectionTimeoutMs", "closeAfterIdleMs", "gracefulShutdownTimeoutMs"]) {
      void build({ [name]: MAX_TIMER_MS }).close();
      for (const bad of [MAX_TIMER_MS + 1, 2147483648, 1e12]) {
        expect(() => build({ [name]: bad })).toThrow(RangeError);
      }
    }
  });

  test("maxResponseBodySize must be a finite number", () => {
    for (const bad of [NaN, Infinity, "100", {}]) {
      expect(() => build({ maxResponseBodySize: bad })).toThrow(RangeError);
    }
    for (const maxResponseBodySize of [0, -1, 100]) void build({ maxResponseBodySize }).close();
  });
});

const noopLogger = { debug() {}, warn() {}, info() {}, error() {} };
const neverFactory = (_signal: AbortSignal) => new Promise<ApnsConnection>(() => {});
const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));

describe("acquisition bounds (hardening parity)", () => {
  test("a full bounded queue returns an explicit overload", async () => {
    const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 1, 0);
    pool.acquire().catch(() => {});
    const second = pool.acquire();
    second.catch(() => {});
    await expect(pool.acquire()).rejects.toBeInstanceOf(OverloadError);
    let secondSettled = false;
    second.then(() => { secondSettled = true; }, () => { secondSettled = true; });
    await delay(30);
    expect(secondSettled).toBe(false);
  });

  test("an acquisition times out against the acquire deadline (cold dial)", async () => {
    const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 0, 50);
    await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
  });

  test("a queued acquisition times out and frees its queue slot", async () => {
    const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 1, 50);
    pool.acquire().catch(() => {});
    const second = pool.acquire();
    await expect(second).rejects.toBeInstanceOf(AcquireTimeoutError);
    let overloaded = false;
    const third = pool.acquire();
    third.catch((e) => { overloaded = e instanceof OverloadError; });
    await delay(20);
    expect(overloaded).toBe(false);
  });
});

describe("response body limit (hardening parity)", () => {
  test("rejects an oversized reply body and reuses the connection", async () => {
    let count = 0;
    const { server, port } = await startServer({
      rawResponder: (stream) => {
        count++;
        if (count === 1) {
          stream.respond({ ":status": 200 }, { endStream: false });
          stream.write(Buffer.alloc(64));
          stream.end();
        } else {
          stream.respond({ ":status": 200, "apns-id": randomUUID() }, { endStream: true });
        }
      },
    });
    const client = tokenClient(port, { maxResponseBodySize: 5 });
    try {
      await expect(client.sendNotification(notification())).rejects.toBeInstanceOf(ResponseTooLargeError);
      const ok = await client.sendNotification(notification());
      expect(ok.accepted).toBe(true);
    } finally {
      await client.close();
      await server.shutdown();
    }
  });
});

describe("caller cancellation (hardening parity)", () => {
  test("pre-submission abort is not delivery-unknown", async () => {
    const { server, port } = await startServer();
    const client = tokenClient(port);
    const controller = new AbortController();
    controller.abort();
    try {
      const err = await client
        .sendNotification(notification(), { signal: controller.signal })
        .then(() => null, (e) => e);
      expect(err).toBeInstanceOf(RequestCancelledError);
      expect((err as RequestCancelledError).deliveryUnknown).toBe(false);
    } finally {
      await client.close();
      await server.shutdown();
    }
  });

  test("post-submission abort is delivery-unknown", async () => {
    let resolveReceived!: () => void;
    const received = new Promise<void>((r) => {
      resolveReceived = r;
    });
    const { server, port } = await startServer({
      rawResponder: () => {
        resolveReceived(); // signal receipt; stall (never respond)
      },
    });
    const client = tokenClient(port);
    const controller = new AbortController();
    const pending = client.sendNotification(notification(), { signal: controller.signal });
    pending.catch(() => {});
    await received; // deterministically submitted, no guessed delay
    controller.abort();
    try {
      const err = await pending.then(() => null, (e) => e);
      expect(err).toBeInstanceOf(RequestCancelledError);
      expect((err as RequestCancelledError).deliveryUnknown).toBe(true);
    } finally {
      await client.close();
      await server.shutdown();
    }
  });
});

describe("client-side stream cap (hardening parity)", () => {
  test("serializes concurrent sends under maxConcurrentStreams=1", async () => {
    const { server, port } = await startServer({
      rawResponder: (stream) => {
        setTimeout(() => {
          if (!stream.destroyed) stream.respond({ ":status": 200, "apns-id": randomUUID() }, { endStream: true });
        }, 60);
      },
    });
    const client = tokenClient(port, { maxConcurrentStreams: 1 });
    try {
      const [a, b] = await Promise.all([
        client.sendNotification(notification()),
        client.sendNotification(notification({ token: DEVICE_TOKEN })),
      ]);
      expect(a.accepted).toBe(true);
      expect(b.accepted).toBe(true);
    } finally {
      await client.close();
      await server.shutdown();
    }
  });
});
