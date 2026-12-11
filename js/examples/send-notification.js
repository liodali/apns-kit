/**
 * Sends one notification with token-based authentication.
 *
 *   APNS_KEY_PATH=./AuthKey_ABC123DEFG.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
 *   APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex token> bun examples/send-notification.js
 *
 * Set APNS_PRODUCTION=1 to use the production gateway instead of the sandbox. Runs from a clone with Bun or Node;
 * in your own project, import from "apns-kit" instead of "../src/index.js". The .p8 is a real secret: keep it out
 * of version control (see the repository .gitignore).
 */
import {
    ApnsClient,
    ApnsPayloadBuilder,
    ApnsSigningKey,
    DEVELOPMENT_APNS_HOST,
    PRODUCTION_APNS_HOST,
    PushType,
    sanitizeTokenString,
} from "../src/index.js";

const env = (name) => {
    const value = process.env[name];
    if (!value) throw new Error(`Missing environment variable ${name}`);
    return value;
};

const client = new ApnsClient({
    host: process.env["APNS_PRODUCTION"] ? PRODUCTION_APNS_HOST : DEVELOPMENT_APNS_HOST,
    signingKey: await ApnsSigningKey.loadFromPkcs8File(env("APNS_KEY_PATH"), env("APNS_TEAM_ID"), env("APNS_KEY_ID")),
    connectionTimeoutMs: 10_000,
});

try {
    const response = await client.sendNotification({
        token: sanitizeTokenString(env("DEVICE_TOKEN")),
        topic: env("APNS_TOPIC"),
        pushType: PushType.ALERT,
        payload: new ApnsPayloadBuilder()
            .setAlertTitle("apns-kit")
            .setAlertBody("Hello from Bun/Node!")
            .setSound("default")
            .build(),
    });
    if (response.accepted) {
        console.log(`Accepted (apns-id ${response.apnsId})`);
    } else {
        console.log(`Rejected: ${response.rejectionReason}`);
        if (response.tokenInvalidationTimestamp) {
            console.log(`Token invalid since ${response.tokenInvalidationTimestamp.toISOString()}`);
        }
    }
} finally {
    await client.close();
}
