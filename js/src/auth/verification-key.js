import { createPublicKey } from "node:crypto";
import { readFile } from "node:fs/promises";
import { assertP256, parseEcKey } from "./key-util.js";
/**
 * A public key used to verify authentication tokens. Only servers (such as `MockApnsServer`) need verification keys;
 * clients sign tokens with an {@link ApnsSigningKey}.
 */
export class ApnsVerificationKey {
    keyId;
    teamId;
    publicKey;
    constructor(keyId, teamId, publicKey) {
        if (keyId == null)
            throw new TypeError("Key identifier must not be null.");
        if (teamId == null)
            throw new TypeError("Team identifier must not be null.");
        if (publicKey == null)
            throw new TypeError("Key must not be null.");
        if (publicKey.type !== "public")
            throw new TypeError("Verification keys must be public keys.");
        assertP256(publicKey);
        this.keyId = keyId;
        this.teamId = teamId;
        this.publicKey = publicKey;
    }
    /** Loads a verification key from a PEM-encoded (SPKI) public key file. */
    static async loadFromFile(path, teamId, keyId) {
        return ApnsVerificationKey.load(await readFile(path), teamId, keyId);
    }
    /** Loads a verification key from a PEM string, the bare base64 body of one, or DER bytes. */
    static load(spki, teamId, keyId) {
        return new ApnsVerificationKey(keyId, teamId, parseEcKey(spki, "public"));
    }
    /** Derives the verification key that matches a signing key. */
    static fromSigningKey(signingKey) {
        return new ApnsVerificationKey(signingKey.keyId, signingKey.teamId, createPublicKey(signingKey.privateKey));
    }
}
