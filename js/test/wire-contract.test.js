import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import {
    PushType,
    DeliveryPriority,
    SimpleApnsPushNotification,
    buildNotificationHeaders,
    formatExpiration,
} from "../src/notification.js";
import { ApnsPayloadBuilder } from "../src/util/payload-builder.js";
import { parseErrorBody } from "../src/connection.js";
import { LIVE_ACTIVITY_TOPIC_SUFFIX, liveActivityTopic } from "../src/live-activity.js";

// Asserts JavaScript's wire output against the shared cross-language contract
// (spec/wire-contract.json), catching divergence from the other ports even when
// JS's own mock agrees with JS (endpoint review recommendation 4).
const contract = JSON.parse(
    readFileSync(new URL("../../spec/wire-contract.json", import.meta.url), "utf8"),
);
const aps = (builder) => JSON.parse(builder.build()).aps;

describe("shared wire contract", () => {
    test("push-type header values match the shared contract", () => {
        expect(Object.values(PushType).sort()).toEqual([...contract.pushTypeValues].sort());
    });

    test("priority header values match the shared contract", () => {
        expect(Object.values(DeliveryPriority).sort()).toEqual([...contract.priorityValues].sort());
    });

    test("Live Activity topic suffix matches the shared contract", () => {
        expect(LIVE_ACTIVITY_TOPIC_SUFFIX).toBe(contract.liveActivityTopicSuffix);
        expect(liveActivityTopic("com.example.app")).toBe(
            "com.example.app" + contract.liveActivityTopicSuffix,
        );
    });

    test("deliver-once expiration header matches the shared contract", () => {
        expect(formatExpiration(0)).toBe(contract.expirationDeliverOnce);
        const n = new SimpleApnsPushNotification("a".repeat(64), "com.example.app", "{}", {
            expiration: 0,
        });
        expect(buildNotificationHeaders(n)["apns-expiration"]).toBe(contract.expirationDeliverOnce);
    });

    test("payload facts match the shared contract", () => {
        const f = contract.payloadFacts;
        expect(aps(new ApnsPayloadBuilder().setBadgeNumber(f.badge)).badge).toBe(f.badge);
        expect(aps(new ApnsPayloadBuilder().setSound(f.sound)).sound).toBe(f.sound);
        expect(aps(new ApnsPayloadBuilder().setContentAvailable(true))["content-available"]).toBe(
            f.contentAvailable,
        );
        expect(aps(new ApnsPayloadBuilder().setMutableContent(true))["mutable-content"]).toBe(
            f.mutableContent,
        );
        const custom = new ApnsPayloadBuilder().addCustomProperty(f.customKey, f.customValue);
        expect(JSON.parse(custom.build())[f.customKey]).toBe(f.customValue);
    });

    test("error-body reason parsing matches the shared contract", () => {
        for (const e of contract.errorResponses) {
            const body = Buffer.from(JSON.stringify({ reason: e.reason }));
            expect(parseErrorBody(body).reason).toBe(e.reason);
        }
    });
});
