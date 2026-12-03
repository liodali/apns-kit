import { describe, expect, test } from "bun:test";
import { ApnsClient } from "../src/index.js";
import { signingKey, fixture } from "./helpers.js";

const base = () => ({
    host: "localhost",
    signingKey,
    trustedServerCertificates: fixture("ca.pem"),
});
const build = (overrides) => new ApnsClient({ ...base(), ...overrides });

describe("JS numeric option validation", () => {
    test("port must be an integer in 1..65535", () => {
        for (const port of [0, -1, 65536, 1.5, "443", NaN]) {
            expect(() => build({ port })).toThrow(RangeError);
        }
        for (const port of [1, 443, 2197, 65535]) {
            const client = build({ port });
            void client.close();
        }
    });

    test("concurrentConnections must be a positive integer", () => {
        for (const concurrentConnections of [0, -1, 1.5, "2"]) {
            expect(() => build({ concurrentConnections })).toThrow(RangeError);
        }
    });

    test("maxQueuedRequests must be a non-negative integer", () => {
        for (const maxQueuedRequests of [-1, 1.5, "3", NaN]) {
            expect(() => build({ maxQueuedRequests })).toThrow(RangeError);
        }
        for (const maxQueuedRequests of [0, 5]) {
            const client = build({ maxQueuedRequests });
            void client.close();
        }
    });

    test("duration options must be non-negative finite numbers", () => {
        for (const name of ["acquireTimeoutMs", "connectionTimeoutMs", "closeAfterIdleMs", "gracefulShutdownTimeoutMs"]) {
            for (const bad of [-1, NaN, Infinity, "100"]) {
                expect(() => build({ [name]: bad })).toThrow(RangeError);
            }
            const client = build({ [name]: 0 });
            void client.close();
        }
    });

    test("maxResponseBodySize must be a finite number (non-positive uses default)", () => {
        for (const bad of [NaN, Infinity, "100", {}]) {
            expect(() => build({ maxResponseBodySize: bad })).toThrow(RangeError);
        }
        for (const maxResponseBodySize of [0, -1, 100]) {
            const client = build({ maxResponseBodySize });
            void client.close();
        }
    });

    test("tokenExpirationMs must be a positive finite number", () => {
        for (const bad of [0, -1, NaN, "100"]) {
            expect(() => build({ tokenExpirationMs: bad })).toThrow(RangeError);
        }
        const client = build({ tokenExpirationMs: 1000 });
        void client.close();
    });
});

describe("JS timer-duration boundary", () => {
    const MAX_TIMER_MS = 2147483647; // 2^31 - 1, Node's maximum setTimeout delay
    test("timer durations accept the maximum and reject overflow", () => {
        for (const name of ["acquireTimeoutMs", "connectionTimeoutMs", "closeAfterIdleMs", "gracefulShutdownTimeoutMs"]) {
            // The maximum supported boundary is accepted.
            const client = build({ [name]: MAX_TIMER_MS });
            void client.close();
            // Values above it would be clamped to ~1 ms by Node; reject them.
            for (const bad of [MAX_TIMER_MS + 1, 2147483648, 1e12]) {
                expect(() => build({ [name]: bad })).toThrow(RangeError);
            }
        }
    });
});
