/**
 * Creates, reads, lists and deletes a broadcast channel (iOS 18+). Channel management uses its own APNs hosts
 * (ports 2195/2196).
 *
 *   APNS_KEY_PATH=./AuthKey_ABC123DEFG.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
 *   APNS_BUNDLE_ID=com.example.app bun examples/channel-management.js
 *
 * Set APNS_PRODUCTION=1 for the production management host.
 */
import {
    ApnsChannelManagementClient,
    ApnsSigningKey,
    DEVELOPMENT_CHANNEL_MANAGEMENT_HOST,
    MessageStoragePolicy,
    PRODUCTION_CHANNEL_MANAGEMENT_HOST,
} from "../src/index.js";

const env = (name) => {
    const value = process.env[name];
    if (!value) throw new Error(`Missing environment variable ${name}`);
    return value;
};

const bundleId = env("APNS_BUNDLE_ID");

const client = new ApnsChannelManagementClient({
    host: process.env["APNS_PRODUCTION"] ? PRODUCTION_CHANNEL_MANAGEMENT_HOST : DEVELOPMENT_CHANNEL_MANAGEMENT_HOST,
    signingKey: await ApnsSigningKey.loadFromPkcs8File(env("APNS_KEY_PATH"), env("APNS_TEAM_ID"), env("APNS_KEY_ID")),
    connectionTimeoutMs: 10_000,
});

try {
    const created = await client.createChannel(bundleId, { messageStoragePolicy: MessageStoragePolicy.NO_MESSAGE_STORED });
    console.log(`Created channel ${created.channelId}`);

    const config = await client.readChannel(bundleId, created.channelId);
    console.log(`Read channel: push-type=${config.pushType} storage-policy=${config.messageStoragePolicy}`);

    const listed = await client.listChannels(bundleId);
    console.log(`App has ${listed.channels.length} channel(s)`);

    await client.deleteChannel(bundleId, created.channelId);
    console.log("Deleted channel");
} finally {
    await client.close();
}
