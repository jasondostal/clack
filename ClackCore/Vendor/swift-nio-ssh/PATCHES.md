# Clack's patch to swift-nio-ssh

This directory is Apple's [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)
**0.15.1** (tag `0.15.1`, commit `d1985926494b624e751b379009dc83f3395fd88a`, the newest
release and upstream `main` when vendored on 2026-11-11), Apache License 2.0
(`LICENSE.txt`). Only the `NIOSSH` library and its unit tests are vendored; the example
client and server and the benchmarks are not. The commit "Vendor swift-nio-ssh 0.15.1,
unchanged" holds the pristine copy, so `git diff` against it shows the whole patch.

Why vendor: 0.15.1 has no RSA keys or signatures, no keyboard-interactive user
authentication and no agent forwarding, and no public extension point for any of them
(key types, user auth offers, channel types and channel requests are closed enums).
Clack needs all three, and does not depend on third-party forks.

Every changed region is marked `CLACK PATCH` (to `END CLACK PATCH` where it spans more
than a line). Four source files are new and entirely Clack's (`*+Clack.swift`), and one
test file (`Tests/NIOSSHTests/AgentForwardingClackTests.swift`).

## What it changes

**RSA keys (RFC 8332), on swift-crypto's `_CryptoExtras` RSA**

- `NIOSSHPrivateKey(rsaKey:)` (new, public; refuses keys under 2048 bits). As a client
  key it signs user auth with rsa-sha2-512 or rsa-sha2-256, picked from the server's
  `server-sig-algs`; as a server host key it signs with rsa-sha2-512.
- `NIOSSHPublicKey` reads and writes `ssh-rsa` keys (`mpint e, mpint n`), so RSA host
  keys parse, verify, compare and print (`String(openSSHPublicKey:)`). Keys under 2048
  bits are refused with the new `NIOSSHError.ErrorType.rsaKeyTooSmall`.
- `NIOSSHSignature` reads and writes `rsa-sha2-256` / `rsa-sha2-512` signatures. An
  `ssh-rsa` (SHA-1) signature is still an unknown signature, and `ssh-rsa` is still not
  in `knownAlgorithms`, so SHA-1 is never made or accepted.
- The client offers `rsa-sha2-512,rsa-sha2-256` host keys after the ed25519 and ECDSA
  ones, and accepts an `ssh-rsa` key for them only with a signature of the negotiated
  algorithm.
- User auth requests and their signed payloads name `rsa-sha2-*` as the algorithm of an
  RSA key (RFC 8332 §3.2). With `server-sig-algs` present but listing neither SHA-2
  algorithm, signing fails with the new `ErrorType.noCommonRSASignatureAlgorithm`.
- `_CryptoExtras` is added to the target's dependencies (`Package.swift`).

**server-sig-algs (RFC 8308)**

- A client's first KEXINIT lists the `ext-info-c` pseudo-algorithm (not on rekeys, never
  from a server).
- `SSH_MSG_EXT_INFO` (7) is parsed and written; the client keeps `server-sig-algs` from
  it (received right after the server's NEWKEYS, during user auth, or ignored later).

**Keyboard-interactive (RFC 4256)**

- Messages: `SSH_MSG_USERAUTH_INFO_REQUEST` (60) and `_INFO_RESPONSE` (61), and the
  `keyboard-interactive` method in `SSH_MSG_USERAUTH_REQUEST`. Number 60 is shared with
  PK_OK: a message starting with a known key algorithm (or shaped exactly like a PK_OK)
  is still read as PK_OK, anything else as an info request. This client never sends a
  public key query, so it never gets a real PK_OK.
- `NIOSSHAvailableUserAuthenticationMethods.keyboardInteractive` (not part of `.all`).
- Client: `NIOSSHUserAuthenticationOffer.Offer.keyboardInteractive`, and a new delegate
  protocol `NIOSSHClientInteractiveUserAuthenticationDelegate` that answers
  `NIOSSHKeyboardInteractiveChallenge`s and is told about partial success (RFC 4252
  §5.1) through a `partialSuccess:` variant of `nextAuthenticationType`.
- Server (used by Clack's tests): `NIOSSHUserAuthenticationRequest.Request` gains
  `.keyboardInteractive` and `.keyboardInteractiveResponse`, and
  `NIOSSHUserAuthenticationOutcome.keyboardInteractive(challenge)` sends questions.

**Agent forwarding (OpenSSH PROTOCOL §2.1)** (`Agent+Clack.swift`)

- `SSHChannelType.agentForwarding` (new public case): the `auth-agent@openssh.com`
  channel a server opens for each program that talks to the forwarded agent. It is
  parsed and written (no type-specific data) and reaches a client's
  `inboundChildChannelInitializer` with that type. Other unknown channel types are still
  refused by the parser, as upstream does.
- `SSHChannelRequestEvent.AgentForwardingRequest` (new, public): the
  `auth-agent-req@openssh.com` session channel request (no data beyond want-reply). A
  child channel sends it from `triggerUserOutboundEvent`, and a received one is fired
  as this event (a server sees it; a refusal comes back as `ChannelFailureEvent`).
- `NIOSSHPrivateKey.agentSignature(for:rsaAlgorithm:)` (new, public) signs arbitrary
  data the way an agent answers `SSH_AGENTC_SIGN_REQUEST` (draft-miller-ssh-agent
  §4.5) and returns the wire-format signature; RSA only with rsa-sha2-256/512
  (`AgentRSASignatureAlgorithm` has no SHA-1). `isRSAKey` (new, public) tells RSA keys
  apart. The agent protocol itself is Clack's (`ClackSSH/SSHAgent.swift`), not here.

**Upstream tests**

Two adjustments, both marked: `HostKeyTests.testUnrecognisedKey` uses `ssh-dss` as its
unknown key type (`ssh-rsa` is known now), and four exhaustive switches in
`UserAuthenticationStateMachineTests` gained the new `.infoRequest` case. All 346
upstream tests pass, with the 6 of `AgentForwardingClackTests` beside them (bytes laid
out by hand from PROTOCOL §2.1, the request and an agent channel end to end in memory,
a refused agent channel, agent signatures verified): 352 in all,
`cd ClackCore/Vendor/swift-nio-ssh && swift test`.

Clack's own tests of the patch are in `ClackCore/Tests/ClackSSHTests`
(`NIOSSHPatchTests`: bytes laid out from the RFCs; `KeyboardInteractiveTests`,
`OpenSSHRSATests`, `RSAKeyTests`, `LocalSSHDTests`: end to end; `SSHAgentTests` and
`AgentForwardingTests`: the agent protocol, and forwarding against real OpenSSH).

## Updating

To move to a newer upstream: copy its `Sources/NIOSSH` and `Tests/NIOSSHTests` over
these, re-apply the `CLACK PATCH` regions (the three `+Clack.swift` files carry most of
the code), run both test suites, and update the version above. If upstream ever ships
RSA, keyboard-interactive or agent forwarding itself, drop the matching part of this patch.
