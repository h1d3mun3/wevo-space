# Decision 0006: Signature Suites and Post-Quantum Migration

## Status

Accepted — 2026-12-29

Clarified — 2026-12-31, with
[#58](https://www.github.com/h1d3mun3/wevo-space/issues/58) and
[#59](https://www.github.com/h1d3mun3/wevo-space/issues/59): the self-agreement rule in v2,
key spelling, impossible and early dates, checkpoints, and the platform and size limits. The
layout did not change.

## Context

Wevo signatures are long-lived records of promises. No public attack on P-256 is known,
but a future break would allow forging past ones, so we migrate proactively
([wevo#147](https://www.github.com/h1d3mun3/wevo/issues/147), server side
[#54](https://www.github.com/h1d3mun3/wevo-space/issues/54)).

This is the server-side mirror of the client record
([wevo#151](https://www.github.com/h1d3mun3/wevo/issues/151)). Both sides build and
verify the same bytes, so the two must match. It builds on Decisions
[0001](0001-forward-and-backward-compatibility-requirement.md),
[0002](0002-versioning-and-backward-compatibility.md) and
[0005](0005-signature-scheme-version-must-be-signed.md).

### What v1 signs today

Each message is a UTF-8 string built by concatenation. `||` below is concatenation; the
only separator anywhere is the `.` that ends the operation word. The signature is ECDSA
P-256 with SHA-256, DER encoded, then standard Base64.

| Operation | Request | Signed bytes |
|---|---|---|
| propose | `POST /v1/proposes` | `"proposed."` \|\| proposeId \|\| contentHash \|\| creatorPublicKey \|\| sorted(counterpartyPublicKeys) joined \|\| createdAt |
| sign | `PATCH /v1/proposes/:id/sign` | `"signed."` \|\| proposeId \|\| contentHash \|\| signerPublicKey \|\| timestamp |
| honor | `PATCH /v1/proposes/:id/honor` | `"honored."` \|\| proposeId \|\| contentHash \|\| signerPublicKey \|\| timestamp |
| part | `PATCH /v1/proposes/:id/part` | `"parted."` \|\| proposeId \|\| contentHash \|\| signerPublicKey \|\| timestamp |
| dissolve | `DELETE /v1/proposes/:id` | `"dissolved."` \|\| proposeId \|\| contentHash \|\| signerPublicKey \|\| timestamp |

- proposeId: 36-character UUID string. The client sends it uppercase.
- contentHash: the client sends 64 lowercase hex characters (SHA-256 of the message text).
- Public keys: the whole JWK string, byte for byte, e.g.
  `{"crv":"P-256","kty":"EC","x":"…","y":"…"}`.
- createdAt, timestamp: ISO 8601 with milliseconds, as produced by the client.

There are no other signed requests. `GET /v1/proposes/:id` is unsigned, the server signs
no status response, and the sync endpoints use a bearer secret.

### Weaknesses in v1

These were found by reading the code.

1. **No field boundaries.** Fields are concatenated with nothing between them.
2. **`signatureVersion` is not signed** (Decision 0005).
3. **Field formats are not enforced.** `ProposeController.create` verifies the
   `proposeId` as sent, while every later check (including peer sync) uses the uppercase
   form, so a record created with a lowercase ID would be accepted once and then fail to
   sync.
4. **Keys are signed and compared as JSON text**, so two spellings of one key count as
   two identities.

v1 is frozen: its signed bytes do not change. These are addressed in v2.

## Decision

### Suites

- The next suite is **ML-DSA-65 alone**, ID `mldsa65-v1`. P-384 is not adopted: it is
  still elliptic-curve cryptography and would only force a second migration. A hybrid may
  be added later as a separate suite.
- Suites are replaceable. The suite is derived from the public key. **A key or record
  without a tag is `p256-v1`, and existing data is never rewritten.** An unknown key is
  rejected with an explicit error.
- **v1 is P-256 only and frozen. New suites sign a v2 message layout**
  (`signatureVersion = 2`).
- **Both participants of a propose use the same suite.** A mixed propose is rejected, both
  on client writes and on peer sync.
- **The creator cannot be one of the counterparties.** Such a propose is rejected, both on
  client writes and on peer sync. The server starts rejecting it only after a client release
  that prevents it has shipped
  ([wevo#161](https://www.github.com/h1d3mun3/wevo/issues/161)). That wait concerns v1,
  where such proposes may exist; v2 has rejected them from the start.
- There is no bridging between old and new identities (no cross-signing or key
  succession), and users do not choose per-suite trust levels in this work.

### Server role

- The server verifies and relays. **It does not judge trust**: P-256 writes and sync stay
  accepted.
- No per-record trust level is stored.
- The verifier selects the layout from the record's `signatureVersion`, rejects a version
  that does not fit the key's suite, and never falls back to v1 (Decision 0005). The
  `signatureVersion == 1` guard in `SyncService` is widened to the exact set the build
  understands.

### Public key and signature format for `mldsa65-v1`

Public key: a JWK of key type `AKP`
([RFC 9964](https://www.rfc-editor.org/rfc/rfc9964)), written in exactly one form —
these three members, in this order, without whitespace:

```json
{"alg":"ML-DSA-65","kty":"AKP","pub":"<base64url, no padding>"}
```

- `alg` and `pub` are required, `priv` must not appear in a public key, and `alg` is
  `ML-DSA-65` (RFC 9964 sections 3 and 5).
- `pub` is the 1,952-byte FIPS 204 public key: 2,603 base64url characters.
- Rejecting any other spelling is our rule, not the RFC's. It avoids weakness 4. The key is
  decoded, written again in this form, and compared with the received string byte for byte.
  This also rejects JSON escapes, padding, and unused bits set in the last character.

Fingerprint: the same method as for `p256-v1` — SHA-256 of the raw public key (the
decoded `pub`), first 16 bytes, uppercase hex joined by `:`. The RFC 9964 JWK thumbprint
is not used, because interoperability with other software is not a goal.

Signature:

- Pure ML-DSA (not HashML-DSA) with an **empty context string**, as RFC 9964 requires for
  JOSE. 3,309 raw bytes.
- Carried as **standard Base64** (4,412 characters), like v1. The RFC's base64url rule is
  for JWS, which Wevo does not use.
- Signing may be randomized, so implementations must not compare signature bytes to
  decide whether two records are the same act.

Private keys are a client matter. RFC 9964 defines `priv` as the 32-byte seed.

The RFC text was checked against two copies of `rfc9964.txt` kept in
unrelated GitHub repositories (identical SHA-256
`8c42035b948301b197d431de8b3f40019bdaa3bb40150dc523306923948f34cf`), because
rfc-editor.org could not be resolved. It has not been compared with the official copy,
which still could not be reached when this record was accepted.

### Protocol and storage

- The routes stay under `/v1`. `POST /v1/proposes` gains an optional `signatureVersion`
  (absent means 1). It is an additive change in the sense of Decision 0002.
- Any change to a file format raises its `version`, so older builds can ask the user to
  update.
- `signatureVersion` 1 goes with `p256-v1` keys only, and 2 with new-suite keys only. A
  propose whose declared or defaulted version does not fit its keys is rejected. The other
  operations use the version stored with the propose.
- A release that adds a suite **clears the peer-sync checkpoints once** and refetches.
  Traffic rises once and then settles
  ([#59](https://www.github.com/h1d3mun3/wevo-space/issues/59)). Nothing is deleted: each
  checkpoint is stored under a key that names the supported suites, so a new set of suites
  starts without one. An older version keeps its own, also after a rollback.

## The v2 signed message layout

Permanent once released.

### Notation

- `||` is concatenation. `F(x)` = the length of `x` in bytes as a 4-byte big-endian
  unsigned integer, followed by `x`. Every field, without exception, is written as `F(x)`.
- A string in quotes is its ASCII bytes, without a terminator.

### Messages

```
header(op) = F("wevo") F("2") F("mldsa65-v1") F(op)

proposed   = header("proposed")
             F(proposeId)
             F(contentHash)
             F(creatorPublicKey)
             F(counterpartyCount)
             F(counterpartyPublicKey 1) … F(counterpartyPublicKey n)
             F(createdAt)

signed     = header("signed")    T
honored    = header("honored")   T
parted     = header("parted")    T
dissolved  = header("dissolved") T

T          = F(proposeId)
             F(proposalHash)
             F(signerPublicKey)
             F(timestamp)
```

### Fields

| Field | Signed bytes | Form in requests and responses |
|---|---|---|
| proposeId | 16 bytes, the UUID in the order it is written (RFC 9562) | 36-character `8-4-4-4-12` string, either case |
| contentHash | 32 raw bytes | 64 lowercase hex characters |
| creator / counterparty / signer public key | 1,952 raw bytes (the decoded `pub`) | the canonical JWK above |
| counterpartyCount | 4-byte big-endian unsigned integer, 1 to 64 | not sent; the length of the array |
| createdAt, timestamp | 24 ASCII bytes | `YYYY-MM-DDTHH:MM:SS.sssZ` |
| proposalHash | 32 bytes: SHA-256 of the complete `proposed` message | not sent; each side computes it |

Rules:

- Counterparties are signed in ascending order of their raw public key bytes, compared as
  unsigned bytes. The order of the array in a request does not matter. Duplicates are
  rejected.
- createdAt and timestamp are signed exactly as transmitted: digits where the pattern has
  letters, three fraction digits, UTC with `Z`. An implementation that stores them as date
  values must be able to reproduce the same string, so storing the string is the safe way.
- Implementations may differ on whether they accept dates before 1582-10-15 (the change
  from the Julian to the Gregorian calendar). No limit is imposed, and signatures are
  unaffected because the signed bytes are the string as sent.
- Both must name a time that exists: February 30, hour 24 and second 60 are rejected.
- Any value that does not have the form above is rejected before verification.
- The message is passed to pure ML-DSA as is, without pre-hashing.
- `proposalHash` binds every transition to the creator, the counterparties, the content
  and `createdAt`. `contentHash` is therefore not repeated in transitions.

With one counterparty: `proposed` is 4,043 bytes; `signed` and `parted` 2,077,
`honored` 2,078, `dissolved` 2,080. Test vectors shared by both sides will pin the bytes
([wevo#157](https://www.github.com/h1d3mun3/wevo/issues/157)).

### Why this layout

It is unambiguous by construction, needs no escaping or canonicalization, and is only
byte appends, so Apple platforms and Linux have nothing to disagree about. The cost: it
is not readable in logs, and the `String`-based sign and verify APIs on both sides have
to take `Data`.

Considered and not chosen: newline-delimited text (safe only while no field can contain a
newline) and canonical JSON (Apple and Linux JSON encoders can produce different bytes).

## Consequences

- This breaks nothing that exists: v1 bytes, records and verification are unchanged.
- **Older servers** cannot hold new-suite records. They reject an `AKP` key on client
  writes (it has no `x` / `y`) and skip a record with `signatureVersion` 2 on sync. A
  skipping server still advances its checkpoint, hence the one-time refetch.
- **Older clients** cannot verify new-suite data. Raising a file version helps only where
  the reader checks it. Propose import gains that check in
  [wevo#158](https://www.github.com/h1d3mun3/wevo/pull/158)
  ([wevo#150](https://www.github.com/h1d3mun3/wevo/issues/150)). All of the client's
  post-quantum work, including that check, ships in one release, so builds released before
  it still do not have it: 3.0.0, for example, does not import a new-suite propose and
  shows no message, only logging the failure.
- Records grow from about 1 KB to tens of KB (two keys of 2.6 KB and 4.4 KB per
  signature). A batch of 500 such records is far above the 1 MB request limit of
  `POST /v1/sync/proposes/batch`. The limits stay as they are: fewer records fit into a batch,
  and a single one with 64 counterparties and all their signatures can be too large for it.
  Servers do not use that endpoint; they pull from each other, which is unaffected. A server requests 100 records at a time from its peers instead of 500, and a pull
  that reaches its 30-second budget continues in the next cycle
  ([#58](https://www.github.com/h1d3mun3/wevo-space/issues/58)).
- ML-DSA-65 verification
  ([#58](https://www.github.com/h1d3mun3/wevo-space/issues/58)) and the checkpoint reset
  ([#59](https://www.github.com/h1d3mun3/wevo-space/issues/59)) ship in one pull request.
- ML-DSA on Apple platforms requires macOS 26, so that is now the minimum for running the
  server on a Mac ([#58](https://www.github.com/h1d3mun3/wevo-space/issues/58)). Linux is
  unaffected.
- The client's decision numbers have diverged from this repository's, so its mirror of
  this record will not be numbered 0006. The two link to each other by title.
