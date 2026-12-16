# Export compliance: fact sheet

This is not legal advice and does not decide anything. It lists the facts App Store
Connect's encryption questions ask about, checked against the code on 2026-11-11, so the
owner can answer them (and file any documentation) himself.

## Clack 1.2

Rex carries its control and terminal data inside the existing SSH transport. The client uses libghostty-vt for terminal snapshots. Build 6 retains the encryption declaration from 1.1. App Store Connect recorded `usesNonExemptEncryption` as `false` for this build.

## Original declaration

Build 1 was uploaded without `ITSAppUsesNonExemptEncryption`; the owner answered the
questions in App Store Connect on 2026-11-11 (standard algorithms in addition to the
OS's; not available in France) and it recorded "uses non-exempt encryption: no" with no
documentation requested. The key is now `false` in project.yml for later builds. (With
`true` and no filed documentation App Store Connect refuses the upload.)

Possibly useful once answered: if Apple issues an export compliance code for the app,
it can be added as `ITSEncryptionExportComplianceCode` so later builds skip the question.

## France

The owner decided Clack will **not be available in France at launch** (France requires
its own declaration for encryption products). In App Store Connect: Pricing and
Availability -> deselect France. That is a per-app availability setting, not something
in the binary.

## Purpose of the encryption

Authentication and confidentiality of the user's own remote terminal and file transfer
sessions (SSH, mosh, SFTP), and protection of the user's keys and passwords on the
device. No proprietary or non-standard algorithms. No encryption is offered as a
general-purpose service to other apps or users.

## Algorithms, and where each comes from

All standard, published algorithms.

| Use | Algorithms | Implemented by |
|---|---|---|
| SSH transport encryption | AES-256-GCM, AES-128-GCM (`aes256-gcm@openssh.com`, `aes128-gcm@openssh.com`) | swift-nio-ssh (open source, Apple), cipher from **Apple CryptoKit (OS)** via swift-crypto |
| SSH key exchange | Curve25519 ECDH (`curve25519-sha256`), ECDH on NIST P-256/P-384/P-521, SHA-2 | swift-nio-ssh, primitives from **CryptoKit (OS)** |
| SSH host and user keys (signatures) | Ed25519, ECDSA P-256/P-384/P-521 | swift-nio-ssh + **CryptoKit (OS)** |
| RSA host and user keys (signatures) | RSA PKCS#1 v1.5 with SHA-256/SHA-512 (`rsa-sha2-256`, `rsa-sha2-512`); 2048 bits minimum; no SHA-1 | swift-crypto `_CryptoExtras`, backed by **BoringSSL (bundled in the app)** |
| Secure Enclave keys | ECDSA P-256 in the Secure Enclave | **CryptoKit / Security framework (OS)** |
| Key generation on the device | Ed25519 | **CryptoKit (OS)** |
| Mosh transport | AES-128-OCB3 (RFC 7253) authenticated encryption, the mosh protocol's cipher | **Our own code** for the OCB mode (ClackCore/Sources/ClackMosh/OCB.swift); the AES block cipher is **CommonCrypto (OS)**. The session key comes from mosh-server over the SSH connection. |
| Decrypting passphrase-protected OpenSSH key files (import only) | bcrypt_pbkdf (Blowfish-based KDF), then AES-CTR/CBC/GCM | **Our own code** for bcrypt_pbkdf and Blowfish (ClackSSH/OpenSSHKeyCipher.swift, BlowfishTables.swift), SHA-512 from CryptoKit, AES from **CommonCrypto / CryptoKit (OS)**. Decryption only. |
| Decrypting passphrase-protected PEM RSA key files (import only) | AES-128/192/256-CBC or 3DES-CBC, key derived with MD5 (the legacy OpenSSL PEM scheme) | AES/3DES from **CommonCrypto (OS)**; MD5 from CryptoKit; the derivation loop is **our own code** (ClackSSH/RSAKeys.swift) |
| Fingerprints, sync entry names | SHA-256 | **CryptoKit (OS)** |
| Storage of keys/passwords | Keychain, optional iCloud Keychain | **Security framework (OS)** |
| Compression (mosh) | zlib (not encryption) | OS libz |

Notes:
- swift-crypto's `Crypto` module on iOS re-exports Apple CryptoKit. Its `_CryptoExtras`
  module, used for RSA, links the package's **BoringSSL copy into the app** (checked in
  the build products: BoringSSL symbols are present). So the app contains BoringSSL's
  libcrypto, although Clack only calls it for RSA.
- No TLS/HTTPS code of our own; the app makes no HTTPS requests.
- The SSH library is swift-nio-ssh 0.15.1 with Clack's changes (RSA, server-sig-algs,
  keyboard-interactive), vendored in ClackCore/Vendor/swift-nio-ssh. Keyboard-interactive
  sign-in adds no algorithm.

## Questions App Store Connect asks (facts for each)

- Does the app use encryption? Yes (above).
- Is it limited to exempt uses (e.g. only calling the OS's encryption, or only
  authentication)? The facts: most primitives are the OS's, but the app implements
  SSH and mosh protocols (open-source swift-nio-ssh, and our own mosh/OCB code) that
  encrypt user data in transit, and includes our own OCB mode and bcrypt_pbkdf/Blowfish.
  Whether that is "exempt" or needs documentation (for example a US BIS self-classification
  report for mass-market encryption under 740.17(b)(1)) is the owner's legal call.
- Is the encryption proprietary or non-standard? No: all algorithms are published
  standards (RFC 4253/5656/8709/8731 for SSH, RFC 7253 for OCB, NIST FIPS 197 for AES,
  OpenBSD bcrypt_pbkdf).
- Is the app available in France? No (owner's decision), see above.
