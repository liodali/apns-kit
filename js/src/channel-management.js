import { ApnsHttp2Client } from "./base-client.js";
import { headerValue, parseErrorBody } from "./connection.js";
import { DEVELOPMENT_CHANNEL_MANAGEMENT_HOST, DEVELOPMENT_CHANNEL_MANAGEMENT_PORT, PRODUCTION_CHANNEL_MANAGEMENT_HOST, PRODUCTION_CHANNEL_MANAGEMENT_PORT, } from "./constants.js";
import { ApnsError } from "./errors.js";
/** Whether APNs stores broadcasts for devices that are offline. Fixed when the channel is created. */
export const MessageStoragePolicy = {
    /** Nothing is stored; allows a higher publishing budget. Suited to frequent updates such as live scores. */
    NO_MESSAGE_STORED: 0,
    /** The most recent message is stored for up to 8 hours. Suited to infrequent updates such as flight status. */
    MOST_RECENT_MESSAGE_STORED: 1,
};
/**
 * Raised when APNs rejects a channel management request. Handling depends on the status: 400/403/404/405/410/413
 * rejections are permanent for the unchanged request (fix the request or credentials first); 429 means throttling
 * (back off, then retry); 500 and 503 are transient service failures (retry later). Don't retry other rejections
 * unchanged.
 */
export class ChannelManagementError extends ApnsError {
    statusCode;
    reason;
    apnsRequestId;
    constructor(statusCode, reason, apnsRequestId) {
        super(`APNs rejected the channel management request with status ${statusCode}${reason ? ` (${reason})` : ""}.`);
        this.statusCode = statusCode;
        this.reason = reason;
        this.apnsRequestId = apnsRequestId;
    }
}
const CHANNEL_PUSH_TYPE = "LiveActivity";
function defaultPortFor(host) {
    if (host === PRODUCTION_CHANNEL_MANAGEMENT_HOST)
        return PRODUCTION_CHANNEL_MANAGEMENT_PORT;
    if (host === DEVELOPMENT_CHANNEL_MANAGEMENT_HOST)
        return DEVELOPMENT_CHANNEL_MANAGEMENT_PORT;
    return 443;
}
export function appPath(bundleId, resource) {
    if (!bundleId || bundleId.includes("/")) {
        throw new TypeError(`Invalid bundle ID: ${bundleId}`);
    }
    return `/1/apps/${encodeURIComponent(bundleId)}/${resource}`;
}
/**
 * Manages the broadcast channels that Live Activities subscribe to (iOS 18+): create a channel per event, share its
 * ID with your app, send updates with `ApnsClient.sendBroadcastNotification`, and delete the channel when the event
 * is over. Apps can have up to 10,000 channels per environment, and channels can't be shared across environments.
 *
 * Channel management uses its own APNs hosts: `DEVELOPMENT_CHANNEL_MANAGEMENT_HOST` (port 2195) and
 * `PRODUCTION_CHANNEL_MANAGEMENT_HOST` (port 2196). Methods reject with {@link ChannelManagementError} when APNs
 * rejects a request, and with other errors when the request could not be sent.
 *
 * @see https://developer.apple.com/documentation/usernotifications/sending-channel-management-requests-to-apns
 */
export class ApnsChannelManagementClient extends ApnsHttp2Client {
    constructor(options) {
        super(options, defaultPortFor(options?.host));
    }
    /** Creates a channel and returns its ID. The storage policy cannot be changed later. */
    async createChannel(bundleId, options) {
        const response = await this.send({ ":method": "POST", ":path": appPath(bundleId, "channels") }, options, JSON.stringify({ "message-storage-policy": options.messageStoragePolicy, "push-type": CHANNEL_PUSH_TYPE }), 201);
        const channelId = headerValue(response.headers, "apns-channel-id");
        if (!channelId) {
            throw new ApnsError("APNs created a channel but did not return its ID.");
        }
        return { channelId, apnsRequestId: headerValue(response.headers, "apns-request-id") };
    }
    /** Reads a channel's configuration. */
    async readChannel(bundleId, channelId, options = {}) {
        const response = await this.send({ ":method": "GET", ":path": appPath(bundleId, "channels"), "apns-channel-id": channelId }, options, undefined, 200);
        const body = JSON.parse(response.body.toString("utf8"));
        return {
            channelId,
            messageStoragePolicy: body["message-storage-policy"],
            pushType: String(body["push-type"]),
            apnsRequestId: headerValue(response.headers, "apns-request-id"),
        };
    }
    /**
     * Deletes a channel. This can't be undone, and APNs may still deliver messages it already stored for the channel.
     */
    async deleteChannel(bundleId, channelId, options = {}) {
        const response = await this.send({ ":method": "DELETE", ":path": appPath(bundleId, "channels"), "apns-channel-id": channelId }, options, undefined, 204);
        return { apnsRequestId: headerValue(response.headers, "apns-request-id") };
    }
    /** Lists the IDs of every active channel of an app. */
    async listChannels(bundleId, options = {}) {
        const response = await this.send({ ":method": "GET", ":path": appPath(bundleId, "all-channels") }, options, undefined, 200);
        const body = response.body.length > 0 ? JSON.parse(response.body.toString("utf8")) : {};
        const channels = Array.isArray(body.channels) ? body.channels.map(String) : [];
        return { channels, apnsRequestId: headerValue(response.headers, "apns-request-id") };
    }
    async send(headers, options, body, expectedStatus) {
        const requestHeaders = options.apnsRequestId ? { ...headers, "apns-request-id": options.apnsRequestId } : headers;
        const response = await this.request(requestHeaders, body, undefined, options.signal);
        if (response.statusCode !== expectedStatus) {
            throw new ChannelManagementError(response.statusCode, parseErrorBody(response.body).reason, headerValue(response.headers, "apns-request-id"));
        }
        return response;
    }
}
