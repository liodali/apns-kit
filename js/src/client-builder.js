import { readFileSync } from "node:fs";
import { ApnsClient } from "./client.js";
import { DEFAULT_APNS_PORT } from "./constants.js";
/**
 * A fluent builder for {@link ApnsClient}, mirroring Pushy's `ApnsClientBuilder`. Passing an options object to the
 * `ApnsClient` constructor is equivalent.
 *
 * Durations are in milliseconds.
 */
export class ApnsClientBuilder {
    host;
    port = DEFAULT_APNS_PORT;
    options = {};
    /** Sets the host (and optionally port) of the APNs server, e.g. `DEVELOPMENT_APNS_HOST` or `PRODUCTION_APNS_HOST`. */
    setApnsServer(host, port = DEFAULT_APNS_PORT) {
        this.host = host;
        this.port = port;
        return this;
    }
    setClientCredentials(credentials, p12Password) {
        if (typeof credentials === "string") {
            this.options.clientCredentials = { pfx: readFileSync(credentials), passphrase: p12Password ?? "" };
        }
        else if (credentials instanceof Uint8Array) {
            this.options.clientCredentials = { pfx: credentials, passphrase: p12Password ?? "" };
        }
        else {
            this.options.clientCredentials = credentials;
        }
        return this;
    }
    /** Sets the signing key for token-based authentication. Clients may not have both a signing key and TLS credentials. */
    setSigningKey(signingKey) {
        this.options.signingKey = signingKey;
        return this;
    }
    /** Sets the lifetime of authentication tokens. Defaults to 50 minutes; change it only if Apple does. */
    setTokenExpiration(tokenExpirationMs) {
        this.options.tokenExpirationMs = tokenExpirationMs;
        return this;
    }
    /**
     * Sets the certificates to trust for the server, as a path to a PEM file or as PEM data. If not set, the runtime's
     * root store is used.
     */
    setTrustedServerCertificateChain(pemFileOrData) {
        this.options.trustedServerCertificates =
            typeof pemFileOrData === "string" && !pemFileOrData.includes("-----BEGIN")
                ? readFileSync(pemFileOrData)
                : pemFileOrData;
        return this;
    }
    /**
     * Sets extra `tls.connect` options (e.g. `ciphers`, `minVersion`, `secureContext`, or `lookup` for custom DNS), or a
     * function that computes them for each new connection, e.g. to pick up rotated certificates.
     */
    setTlsOptions(tlsOptions) {
        this.options.tlsOptions = tlsOptions;
        return this;
    }
    /** Enables or disables hostname verification. Enabled by default; disable it only for testing. */
    setHostnameVerificationEnabled(enabled) {
        this.options.hostnameVerification = enabled;
        return this;
    }
    /** Sets the maximum number of concurrent connections to the server. Defaults to 1. */
    setConcurrentConnections(concurrentConnections) {
        this.options.concurrentConnections = concurrentConnections;
        return this;
    }
    setMetricsListener(metricsListener) {
        this.options.metricsListener = metricsListener;
        return this;
    }
    /** Tunnels connections through an HTTP proxy using `CONNECT`. */
    setProxy(proxy) {
        this.options.proxy = proxy;
        return this;
    }
    /** Opens raw sockets with a custom factory, e.g. for SOCKS proxies. */
    setSocketFactory(socketFactory) {
        this.options.socketFactory = socketFactory;
        return this;
    }
    setConnectionTimeout(timeoutMs) {
        this.options.connectionTimeoutMs = timeoutMs;
        return this;
    }
    setCloseAfterIdleDuration(closeAfterIdleMs) {
        this.options.closeAfterIdleMs = closeAfterIdleMs;
        return this;
    }
    setGracefulShutdownTimeout(gracefulShutdownTimeoutMs) {
        this.options.gracefulShutdownTimeoutMs = gracefulShutdownTimeoutMs;
        return this;
    }
    setLogger(logger) {
        this.options.logger = logger;
        return this;
    }
    /**
     * Builds a new client.
     *
     * @throws TypeError if no server was set, if neither TLS credentials nor a signing key were set, or if both were
     */
    build() {
        if (this.host === undefined) {
            throw new TypeError("No APNs server address specified.");
        }
        return new ApnsClient({ ...this.options, host: this.host, port: this.port });
    }
}
