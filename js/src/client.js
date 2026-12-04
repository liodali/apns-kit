import { ApnsHttp2Client } from "./base-client.js";
import { DEFAULT_APNS_PORT } from "./constants.js";
import { ClientClosedError } from "./errors.js";
import { buildBroadcastHeaders, parseBroadcastResponse, } from "./live-activity.js";
import { buildNotificationHeaders, parseNotificationResponse, } from "./notification.js";
/**
 * An HTTP/2 client for the Apple Push Notification service. Clients are long-lived and safe to share: create one per
 * credential set at startup and reuse it for every notification.
 *
 * @example
 * ```ts
 * const client = new ApnsClient({
 *   host: DEVELOPMENT_APNS_HOST,
 *   signingKey: await ApnsSigningKey.loadFromPkcs8File("AuthKey_ABC123DEFG.p8", "TEAMID1234", "ABC123DEFG"),
 * });
 *
 * const response = await client.sendNotification({
 *   token: deviceToken,
 *   topic: "com.example.app",
 *   payload: new ApnsPayloadBuilder().setAlertBody("Hello!").build(),
 * });
 * ```
 */
export class ApnsClient extends ApnsHttp2Client {
    constructor(options) {
        super(options, DEFAULT_APNS_PORT);
    }
    /**
     * Sends a push notification to a device (or to a Live Activity push token; see `LiveActivityPushNotification`).
     *
     * The returned promise resolves once the gateway has accepted or rejected the notification. Acceptance means the
     * notification may be delivered at some point; delivery is not guaranteed. Rejection handling depends on the
     * status: 400/404/405/410/413 rejections are permanent — don't send the same notification again unchanged; 403
     * calls for fixing authentication (an expired provider token is refreshed automatically); 429 means throttling
     * (back off, then retry); 500 and 503 are transient service failures (retry later).
     *
     * The promise rejects if the request did not complete (e.g. the connection failed). Failures before submission
     * are retried automatically; a `StreamClosedBeforeReplyError` means the request was submitted but no reply
     * arrived — APNs may have processed it, so resending may duplicate delivery.
     */
    async sendNotification(notification, options = {}) {
        if (this.isClosed) {
            throw new ClientClosedError();
        }
        const start = performance.now();
        try {
            const response = parseNotificationResponse(notification, await this.request(buildNotificationHeaders(notification), notification.payload, () => this.metricsListener.handleNotificationSent?.(notification.topic), options.signal), this.logger);
            this.metricsListener.handleNotificationAcknowledged?.(response, performance.now() - start);
            return response;
        }
        catch (error) {
            this.metricsListener.handleWriteFailure?.(notification.topic);
            throw error;
        }
    }
    /**
     * Broadcasts a Live Activity update to every device subscribed to a channel (iOS 18+). Create channels with
     * `ApnsChannelManagementClient`. Resolves and rejects like {@link ApnsClient.sendNotification}.
     *
     * @see https://developer.apple.com/documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns
     */
    async sendBroadcastNotification(notification, options = {}) {
        if (this.isClosed) {
            throw new ClientClosedError();
        }
        const headers = buildBroadcastHeaders(notification);
        const start = performance.now();
        try {
            const response = parseBroadcastResponse(notification, await this.request(headers, notification.payload, () => this.metricsListener.handleNotificationSent?.(notification.bundleId), options.signal));
            this.metricsListener.handleBroadcastNotificationAcknowledged?.(response, performance.now() - start);
            return response;
        }
        catch (error) {
            this.metricsListener.handleWriteFailure?.(notification.bundleId);
            throw error;
        }
    }
}
