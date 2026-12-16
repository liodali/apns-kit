import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import type { IncomingHttpHeaders } from "node:http2";
import {
  PushType,
  DeliveryPriority,
  SimpleApnsPushNotification,
  buildNotificationHeaders,
  formatExpiration,
  parseNotificationResponse,
} from "../src/notification";
import { ApnsPayloadBuilder } from "../src/util/payload-builder";
import { parseErrorBody } from "../src/connection";
import { LIVE_ACTIVITY_TOPIC_SUFFIX, liveActivityTopic, buildBroadcastHeaders } from "../src/live-activity";
import { appPath, ApnsChannelManagementClient, MessageStoragePolicy } from "../src/channel-management";
import { noopLogger } from "../src/logger";
import { signingKey, fixture, startServer } from "./helpers";

// Asserts TypeScript's wire output against the shared cross-language contract
// (spec/wire-contract.json), catching divergence from the other ports even when
// TS's own mock agrees with TS (endpoint review recommendation 4).
interface EndpointSpec {
  method: string;
  pathPrefix?: string;
  appResource?: string;
  channelHeader?: string;
  pushType?: string;
}
const contract = JSON.parse(readFileSync(new URL("../../spec/wire-contract.json", import.meta.url), "utf8")) as {
  pushTypeValues: string[];
  priorityValues: number[];
  expirationDeliverOnce: string;
  liveActivityTopicSuffix: string;
  payloadFacts: {
    badge: number;
    sound: string;
    contentAvailable: number;
    mutableContent: number;
    customKey: string;
    customValue: string;
  };
  errorResponses: { reason: string }[];
  endpoints: {
    sendNotification: EndpointSpec;
    broadcast: EndpointSpec;
    createChannel: EndpointSpec;
    readChannel: EndpointSpec;
    deleteChannel: EndpointSpec;
    listChannels: EndpointSpec;
    appPathPrefix: string;
  };
  responses: {
    accept: { status: number; apnsId: string; apnsUniqueId: string };
    unregistered: { status: number; reason: string; timestampMs: number };
    badDeviceToken: { status: number; reason: string };
  };
};
const aps = (builder: ApnsPayloadBuilder) => JSON.parse(builder.build()).aps;

describe("shared wire contract", () => {
  test("push-type header values match the shared contract", () => {
    expect((Object.values(PushType) as string[]).sort()).toEqual([...contract.pushTypeValues].sort());
  });

  test("priority header values match the shared contract", () => {
    expect((Object.values(DeliveryPriority) as number[]).sort()).toEqual([...contract.priorityValues].sort());
  });

  test("Live Activity topic suffix matches the shared contract", () => {
    expect(LIVE_ACTIVITY_TOPIC_SUFFIX).toBe(contract.liveActivityTopicSuffix);
    expect(liveActivityTopic("com.example.app")).toBe("com.example.app" + contract.liveActivityTopicSuffix);
  });

  test("deliver-once expiration header matches the shared contract", () => {
    expect(formatExpiration(0)).toBe(contract.expirationDeliverOnce);
    const n = new SimpleApnsPushNotification("a".repeat(64), "com.example.app", "{}", { expiration: 0 });
    expect(buildNotificationHeaders(n)["apns-expiration"]).toBe(contract.expirationDeliverOnce);
  });

  test("payload facts match the shared contract", () => {
    const f = contract.payloadFacts;
    expect(aps(new ApnsPayloadBuilder().setBadgeNumber(f.badge)).badge).toBe(f.badge);
    expect(aps(new ApnsPayloadBuilder().setSound(f.sound)).sound).toBe(f.sound);
    expect(aps(new ApnsPayloadBuilder().setContentAvailable(true))["content-available"]).toBe(f.contentAvailable);
    expect(aps(new ApnsPayloadBuilder().setMutableContent(true))["mutable-content"]).toBe(f.mutableContent);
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

describe("shared endpoint contract", () => {
  const e = contract.endpoints;
  const bundle = "com.example.app";

  test("notification method and path", () => {
    const n = new SimpleApnsPushNotification("tok", bundle, "{}");
    const h = buildNotificationHeaders(n);
    expect(h[":method"]).toBe(e.sendNotification.method);
    expect(h[":path"]).toBe(e.sendNotification.pathPrefix + "tok");
  });

  test("broadcast method, path, and routing headers", () => {
    const h = buildBroadcastHeaders({ bundleId: bundle, channelId: "chan", payload: "{}" });
    expect(h[":method"]).toBe(e.broadcast.method);
    expect(h[":path"]).toBe(e.broadcast.pathPrefix + bundle);
    expect(h[e.broadcast.channelHeader!]).toBe("chan");
    expect(h["apns-push-type"]).toBe(e.broadcast.pushType);
  });

  test("channel operation paths", () => {
    for (const op of ["createChannel", "readChannel", "deleteChannel", "listChannels"] as const) {
      const resource = e[op].appResource!;
      expect(appPath(bundle, resource as "channels" | "all-channels")).toBe(`${e.appPathPrefix}${bundle}/${resource}`);
    }
  });
});

describe("shared endpoint contract — captured channel requests", () => {
  test("channel operation methods, paths, and routing headers", async () => {
    const e = contract.endpoints;
    const bundle = "com.example.app";
    const captured: IncomingHttpHeaders[] = [];
    const { server, port } = await startServer({
      rawResponder: (stream, headers) => {
        captured.push(headers);
        const method = headers[":method"];
        const path = String(headers[":path"] ?? "");
        if (method === "POST") {
          stream.respond({ ":status": 201, "apns-channel-id": "chan" }, { endStream: true });
        } else if (method === "DELETE") {
          stream.respond({ ":status": 204 }, { endStream: true });
        } else if (path.endsWith("/all-channels")) {
          stream.respond({ ":status": 200 });
          stream.end(JSON.stringify({ channels: [] }));
        } else {
          stream.respond({ ":status": 200 });
          stream.end(JSON.stringify({ "message-storage-policy": 0, "push-type": "liveactivity" }));
        }
      },
    });
    const client = new ApnsChannelManagementClient({
      host: "localhost",
      port,
      signingKey,
      trustedServerCertificates: fixture("ca.pem"),
    });
    try {
      const created = await client.createChannel(bundle, { messageStoragePolicy: MessageStoragePolicy.NO_MESSAGE_STORED });
      await client.readChannel(bundle, created.channelId);
      await client.deleteChannel(bundle, created.channelId);
      await client.listChannels(bundle);
    } finally {
      await client.close();
      await server.shutdown();
    }

    const ops = ["createChannel", "readChannel", "deleteChannel", "listChannels"] as const;
    expect(captured.length).toBe(ops.length);
    ops.forEach((op, i) => {
      const spec = e[op];
      const h = captured[i]!;
      expect(h[":method"]).toBe(spec.method);
      expect(h[":path"]).toBe(`${e.appPathPrefix}${bundle}/${spec.appResource}`);
      if (spec.channelHeader) {
        expect(h[spec.channelHeader]).toBe("chan");
      }
    });
  });
});

describe("shared response contract", () => {
  const r = contract.responses;
  const n = new SimpleApnsPushNotification("t", "x", "{}");

  test("accept classification and IDs", () => {
    const a = r.accept;
    const resp = parseNotificationResponse(
      n,
      { statusCode: a.status, headers: { "apns-id": a.apnsId, "apns-unique-id": a.apnsUniqueId }, body: Buffer.alloc(0) },
      noopLogger,
    );
    expect(resp.accepted).toBe(true);
    expect(resp.apnsId).toBe(a.apnsId);
    expect(resp.apnsUniqueId).toBe(a.apnsUniqueId);
  });

  test("unregistered reason and token-invalidation timestamp", () => {
    const u = r.unregistered;
    const resp = parseNotificationResponse(
      n,
      { statusCode: u.status, headers: {}, body: Buffer.from(JSON.stringify({ reason: u.reason, timestamp: u.timestampMs })) },
      noopLogger,
    );
    expect(resp.accepted).toBe(false);
    expect(resp.rejectionReason).toBe(u.reason);
    expect(resp.tokenInvalidationTimestamp?.getTime()).toBe(u.timestampMs);
  });

  test("badDeviceToken reason without a timestamp", () => {
    const b = r.badDeviceToken;
    const resp = parseNotificationResponse(
      n,
      { statusCode: b.status, headers: {}, body: Buffer.from(JSON.stringify({ reason: b.reason })) },
      noopLogger,
    );
    expect(resp.accepted).toBe(false);
    expect(resp.rejectionReason).toBe(b.reason);
    expect(resp.tokenInvalidationTimestamp).toBeNull();
  });
});