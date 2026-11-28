import { headerValue, parseErrorBody } from "./connection.js";
import { DEFAULT_EXPIRATION_PERIOD_MS } from "./constants.js";
/**
 * The type of a push notification, sent as the `apns-push-type` header. Apple requires this header for watchOS 6+
 * and recommends it for all platforms. Several types require a suffix on the `apns-topic` (noted below).
 *
 * @see https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns
 */
export const PushType = {
    /** Paired accessory responses; topic `<bundle ID>.push-type.accessory`. */
    ACCESSORY: "accessory",
    ALERT: "alert",
    BACKGROUND: "background",
    /** Topic `<bundle ID>.complication`. */
    COMPLICATION: "complication",
    /** Reloads controls; topic `<bundle ID>.push-type.controls`. */
    CONTROLS: "controls",
    /** Topic `<bundle ID>.pushkit.fileprovider`. */
    FILEPROVIDER: "fileprovider",
    /** Live Activity updates; topic `<bundle ID>.push-type.liveactivity`. See `LiveActivityPushNotification`. */
    LIVE_ACTIVITY: "liveactivity",
    /** Topic `<bundle ID>.location-query`; token-based authentication only. */
    LOCATION: "location",
    MDM: "mdm",
    /** Topic `<bundle ID>.voip-ptt`. */
    PUSH_TO_TALK: "pushtotalk",
    /** Topic `<bundle ID>.voip`. */
    VOIP: "voip",
    /** WidgetKit widget updates; topic `<bundle ID>.push-type.widgets`. */
    WIDGETS: "widgets",
};
/** The priority with which APNs should deliver a notification, sent as the `apns-priority` header. */
export const DeliveryPriority = {
    /** Deliver immediately. */
    IMMEDIATE: 10,
    /** Deliver at a time that takes the device's power considerations into account. */
    CONSERVE_POWER: 5,
    /** Prioritize the device's power considerations over all other factors; never wake the device. */
    DO_NOT_AWAKEN: 1,
};
/**
 * A simple, immutable push notification with the same defaults as Pushy's `SimpleApnsPushNotification`: it expires
 * one day after creation and is delivered with {@link DeliveryPriority.IMMEDIATE} priority.
 */
export class SimpleApnsPushNotification {
    token;
    topic;
    payload;
    expiration;
    priority;
    pushType;
    collapseId;
    apnsId;
    constructor(token, topic, payload, options = {}) {
        if (token == null)
            throw new TypeError("Destination device token must not be null.");
        if (topic == null)
            throw new TypeError("Destination topic must not be null.");
        if (payload == null)
            throw new TypeError("Payload must not be null.");
        this.token = token;
        this.topic = topic;
        this.payload = payload;
        this.expiration =
            options.expiration !== undefined ? options.expiration : new Date(Date.now() + DEFAULT_EXPIRATION_PERIOD_MS);
        this.priority = options.priority !== undefined ? options.priority : DeliveryPriority.IMMEDIATE;
        this.pushType = options.pushType ?? null;
        this.collapseId = options.collapseId ?? null;
        this.apnsId = options.apnsId ?? null;
    }
    toString() {
        return `SimpleApnsPushNotification{token='${this.token}', payload='${this.payload}', expiration=${this.expiration instanceof Date ? this.expiration.toISOString() : this.expiration}, priority=${this.priority}, pushType=${this.pushType}, topic='${this.topic}', collapseId='${this.collapseId}', apnsId=${this.apnsId}}`;
    }
}
const APNS_PATH_PREFIX = "/3/device/";
/** Builds the HTTP/2 request headers for a device notification. */
export function buildNotificationHeaders(notification) {
    const headers = {
        ":method": "POST",
        ":path": APNS_PATH_PREFIX + notification.token,
    };
    const { expiration, collapseId, priority, pushType, topic, apnsId } = notification;
    const expirationHeader = formatExpiration(expiration);
    if (expirationHeader !== undefined)
        headers["apns-expiration"] = expirationHeader;
    if (collapseId != null)
        headers["apns-collapse-id"] = collapseId;
    if (priority != null)
        headers["apns-priority"] = String(priority);
    if (pushType != null)
        headers["apns-push-type"] = pushType;
    if (topic != null)
        headers["apns-topic"] = topic;
    if (apnsId != null)
        headers["apns-id"] = apnsId;
    return headers;
}
/** Formats an expiration as the `apns-expiration` header value, or `undefined` to omit the header. */
export function formatExpiration(expiration) {
    if (expiration === 0)
        return "0";
    if (expiration instanceof Date)
        return String(Math.max(0, Math.floor(expiration.getTime() / 1000)));
    return undefined;
}
/** Interprets the gateway's reply to a device notification. */
export function parseNotificationResponse(notification, response, logger) {
    const { statusCode } = response;
    const headers = response.headers;
    const apnsId = headerValue(headers, "apns-id");
    const apnsUniqueId = headerValue(headers, "apns-unique-id");
    if (statusCode === 200) {
        return {
            pushNotification: notification,
            accepted: true,
            statusCode,
            apnsId,
            apnsUniqueId,
            rejectionReason: null,
            tokenInvalidationTimestamp: null,
        };
    }
    const error = parseErrorBody(response.body);
    if (response.body.length === 0) {
        logger.warn("Gateway sent an end-of-stream HEADERS frame for an unsuccessful notification.");
    }
    else if (!error.parsed) {
        logger.error(`Failed to parse error response: ${response.body.toString("utf8")}`);
    }
    return {
        pushNotification: notification,
        accepted: false,
        statusCode,
        apnsId,
        apnsUniqueId,
        rejectionReason: error.reason,
        tokenInvalidationTimestamp: error.timestamp,
    };
}
