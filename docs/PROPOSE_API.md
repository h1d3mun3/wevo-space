# WevoSpace Propose API Documentation

## Overview

A Propose is a mechanism for recording and managing multi-party agreements with cryptographic signatures. One **creator** and one or more **counterparties** are involved. All state transitions are secured by signature verification — no authentication tokens are required.

**Base URL**:
- Development: `http://localhost:8080/v1`
- Production: `https://api.wevospace.example.com/v1`

---

## Data Model

### ProposeResponse

| Field | Type | Description |
|---|---|---|
| `id` | UUID | Propose ID (client-generated) |
| `contentHash` | string | Hash of the content |
| `creatorPublicKey` | string | Creator's public key (JWK JSON string) |
| `creatorSignature` | string | Creator's signature (Base64) |
| `counterparties` | CounterpartyInfo[] | List of counterparties and their signatures |
| `honorCreatorSignature` | string? | Creator's honor signature |
| `honorCreatorTimestamp` | string? | Creator's honor timestamp (ISO8601) |
| `partCreatorSignature` | string? | Creator's part signature |
| `partCreatorTimestamp` | string? | Creator's part timestamp (ISO8601) |
| `dissolvedAt` | string? | Dissolution timestamp (ISO8601) |
| `status` | string | Current status (see below) |
| `signatureVersion` | integer | Signed message layout: `1` for P-256 keys, `2` for ML-DSA-65 keys |
| `createdAt` | string | Creation timestamp (ISO8601, client-generated) |
| `updatedAt` | string? | Last updated timestamp (server-managed) |

### CounterpartyInfo

| Field | Type | Description |
|---|---|---|
| `publicKey` | string | Counterparty's public key (JWK JSON string) |
| `signSignature` | string? | Signature for `/sign` (set after signing) |
| `signTimestamp` | string? | Timestamp for `/sign` (ISO8601) |
| `honorSignature` | string? | Signature for `/honor` |
| `honorTimestamp` | string? | Timestamp for `/honor` (ISO8601) |
| `partSignature` | string? | Signature for `/part` |
| `partTimestamp` | string? | Timestamp for `/part` (ISO8601) |

### Status Values

| status | Meaning |
|---|---|
| `proposed` | Created by creator, awaiting all counterparty signatures |
| `signed` | All counterparties signed; agreement established |
| `honored` | Creator + all counterparties submitted honor signatures |
| `dissolved` | Dissolved from `proposed` state |
| `parted` | Any participant submitted a part signature (immediate transition) |

### State Transition Diagram

```
proposed ──sign (all counterparties)──→ signed ──honor (all)──→ honored
    │                                      │
  dissolve                              part (any one → immediate)
    │                                      │
    ↓                                      ↓
dissolved                               parted
```

---

## Signature Specification

A propose uses one signature suite. Its `signatureVersion` must fit the keys, and all participants must use the same suite.

| Suite ID | `signatureVersion` | Algorithm |
|---|---|---|
| `p256-v1` | `1` (default) | P-256 ECDSA |
| `mldsa65-v1` | `2` | ML-DSA-65 (post-quantum) |

`GET /info` lists the suites a server accepts.

### Version 1: `p256-v1`

- Key algorithm: **P-256 ECDSA**
- Public key format: **JWK (JSON Web Key)** — a JSON string with `crv`, `kty`, `x`, `y` fields (x and y are Base64URL-encoded 32-byte coordinates)
- Signature format: Base64-encoded **DER format**

**Public key example:**
```json
{"crv":"P-256","kty":"EC","x":"IrH3k5a8Q2mXvP1nQ7rAbCdEfGhIjKlMnOpQrSt","y":"UvWxYzAaBbCcDdEeFfGgHhIiJjKkLlMmNnOoPp"}
```

#### Message to Sign

The string to sign for each operation is formed by concatenating the following fields (no separator):

| Operation | Message |
|---|---|
| Create | `"proposed." + proposeId + contentHash + creatorPublicKey + counterpartyPublicKeys(sorted & joined) + createdAt` |
| sign | `"signed." + proposeId + contentHash + signerPublicKey + timestamp` |
| dissolve | `"dissolved." + proposeId + contentHash + publicKey + timestamp` |
| honor | `"honored." + proposeId + contentHash + publicKey + timestamp` |
| part | `"parted." + proposeId + contentHash + publicKey + timestamp` |

> **Note**: Use the uppercase UUID string format for `proposeId` (e.g., `550E8400-E29B-41D4-A716-446655440000`).
>
> For **create**, sort `counterpartyPublicKeys` lexicographically and join them (no separator) before signing.

### Version 2: `mldsa65-v1`

- Key algorithm: **ML-DSA-65** (pure, with an empty context string)
- Public key format: exactly `{"alg":"ML-DSA-65","kty":"AKP","pub":"<2,603 base64url characters>"}`. The same key with another member order, whitespace, padding or an extra member is rejected.
- Signature format: standard Base64 of the 3,309 raw bytes (4,412 characters)
- Message to sign: length-prefixed binary fields, defined in [Decision 0006](decisions/0006-signature-suites-and-post-quantum-migration.md#the-v2-signed-message-layout). Transitions sign the SHA-256 hash of the whole `proposed` message.

These rules are checked before the signature, and a violation is a `400`:

- `proposeId` is exactly 36 characters (`8-4-4-4-12`), in either case.
- `contentHash` is 64 lowercase hex characters.
- `createdAt` and `timestamp` have the form `YYYY-MM-DDTHH:MM:SS.sssZ` and name a time that exists (February 30, hour 24 and leap seconds are rejected). There is no minimum year.
- 1 to 64 counterparties, without duplicates. The creator must not be one of them.

### Timestamp Trust Boundary

Timestamps (`createdAt`, `timestamp` fields) are included in the signed message, so they **cannot be tampered with after signing**. However, the value itself is asserted by the signing client and is not verified against a trusted time source.

A client with a manipulated system clock can submit an arbitrary timestamp that passes signature verification. The server accepts any timestamp that is part of a valid signature.

This is a known design trade-off: the standard remedy (a trusted timestamp authority, RFC 3161) would introduce an external dependency that conflicts with Wevo's principle of not relying on third-party infrastructure. Any future time-based feature (e.g., expiry) must account for this limitation.

---

## Endpoints

| Method | Path | Description |
|---|---|---|
| `POST` | `/proposes` | Create a propose |
| `GET` | `/proposes/:id` | Get propose details |
| `PATCH` | `/proposes/:id/sign` | A counterparty signs (auto-transitions to `signed` when all have signed) |
| `DELETE` | `/proposes/:id` | Dissolve (proposed → dissolved) |
| `PATCH` | `/proposes/:id/honor` | Submit honor signature (signed → honored when all submitted) |
| `PATCH` | `/proposes/:id/part` | Submit part signature (signed → parted immediately when any participant submits) |
| `GET` | `/health` | Health check |
| `GET` | `/info` | Server info and peer node list |
| `GET` | `/v1/sync/proposes` | Pull proposes updated after a given timestamp (inter-node sync) |
| `POST` | `/v1/sync/proposes/batch` | Push a batch of proposes to merge (inter-node sync) |

---

## 1. POST /proposes — Create a Propose

The creator creates a new Propose. In version 1, sign `"proposed." + proposeId + contentHash + creatorPublicKey + counterpartyPublicKeys(sorted & joined) + createdAt`.

### Request Body

```json
{
  "proposeId": "550E8400-E29B-41D4-A716-446655440000",
  "contentHash": "abc123def456",
  "creatorPublicKey": "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"IrH3...\",\"y\":\"UvWx...\"}",
  "creatorSignature": "MEUC...",
  "counterpartyPublicKeys": [
    "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"AbCd...\",\"y\":\"EfGh...\"}",
    "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"IjKl...\",\"y\":\"MnOp...\"}"
  ],
  "createdAt": "2026-01-01T00:00:00Z"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `proposeId` | string | ✅ | UUID string (client-generated) |
| `contentHash` | string | ✅ | Hash of the content |
| `creatorPublicKey` | string | ✅ | Creator's public key |
| `creatorSignature` | string | ✅ | Creator's signature |
| `counterpartyPublicKeys` | string[] | ✅ | Counterparty public keys (1 or more) |
| `createdAt` | string | ✅ | ISO8601 creation timestamp |
| `signatureVersion` | integer | — | `1` or `2` (default: `1`). See [Signature Specification](#signature-specification) |

### Responses

| Status | Description |
|---|---|
| 201 Created | Propose created successfully |
| 400 | Invalid `proposeId` format, `counterpartyPublicKeys` is empty, unsupported `signatureVersion`, or keys or values that do not fit it |
| 401 | Signature verification failed |
| 409 Conflict | A Propose with the same ID already exists |

---

## 2. GET /proposes/:id — Get Propose Details

### Request Example

```
GET /v1/proposes/550E8400-E29B-41D4-A716-446655440000
```

### Response (200 OK)

Returns a `ProposeResponse` object (see Data Model above).

### Errors

| Status | Reason |
|---|---|
| 400 | Invalid UUID format |
| 404 | Propose not found |

---

## 3. PATCH /proposes/:id/sign — Counterparty Signs (proposed → signed when all done)

In version 1, a counterparty signs `"signed." + proposeId + contentHash + signerPublicKey + timestamp`.
The Propose transitions to `signed` automatically once **all** counterparties have signed.

### Request Body

```json
{
  "signerPublicKey": "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"AbCd...\",\"y\":\"EfGh...\"}",
  "signature": "MEUC...",
  "timestamp": "2026-01-01T00:00:00Z"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `signerPublicKey` | string | ✅ | Signer's public key (must be a registered counterparty) |
| `signature` | string | ✅ | Signer's signature |
| `timestamp` | string | ✅ | Operation timestamp (ISO8601) |

### Responses

| Status | Description |
|---|---|
| 200 OK | Signed successfully; transitions to `signed` when all counterparties have signed |
| 400 | Invalid Propose ID, or the participant's public key has no known signature suite (`Unsupported public key (no known signature suite)`), or a value does not fit the `signatureVersion` of the Propose |
| 401 | Signature verification failed |
| 403 Forbidden | `signerPublicKey` is not a registered counterparty |
| 404 | Propose not found |
| 409 Conflict | Propose is not in `proposed` state |

---

## 4. DELETE /proposes/:id — Dissolve (proposed → dissolved)

To dissolve, the creator or any counterparty signs, in version 1, `"dissolved." + proposeId + contentHash + publicKey + timestamp`. Only allowed from `proposed` state.

### Request Body

```json
{
  "publicKey": "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"IrH3...\",\"y\":\"UvWx...\"}",
  "signature": "MEUC...",
  "timestamp": "2026-01-02T00:00:00Z"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `publicKey` | string | ✅ | Requester's public key (creator or counterparty) |
| `signature` | string | ✅ | Requester's signature |
| `timestamp` | string | ✅ | Operation timestamp (ISO8601) |

### Responses

| Status | Description |
|---|---|
| 200 OK | Dissolved successfully; transitions to `dissolved` |
| 400 | The participant's public key has no known signature suite (`Unsupported public key (no known signature suite)`), or a value does not fit the `signatureVersion` of the Propose |
| 401 | Signature verification failed |
| 403 Forbidden | Public key does not belong to a participant |
| 404 | Propose not found |
| 409 Conflict | Propose is not in `proposed` state |

---

## 5. PATCH /proposes/:id/honor — Submit Honor Signature (signed → honored)

In version 1, each participant signs `"honored." + proposeId + contentHash + publicKey + timestamp`. Once the creator and **all** counterparties have submitted, the Propose automatically transitions to `honored`.

### Request Body

```json
{
  "publicKey": "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"IrH3...\",\"y\":\"UvWx...\"}",
  "signature": "MEUC...",
  "timestamp": "2026-01-03T00:00:00Z"
}
```

### Responses

| Status | Description |
|---|---|
| 200 OK | Signature recorded; transitions to `honored` when all participants have submitted |
| 400 | The participant's public key has no known signature suite (`Unsupported public key (no known signature suite)`), or a value does not fit the `signatureVersion` of the Propose |
| 401 | Signature verification failed |
| 403 Forbidden | Public key does not belong to a participant |
| 404 | Propose not found |
| 409 Conflict | Propose is not in `signed` state |

---

## 6. PATCH /proposes/:id/part — Submit Part Signature (signed → parted immediately)

In version 1, any participant signs `"parted." + proposeId + contentHash + publicKey + timestamp`. The Propose transitions to `parted` **immediately** when any one participant submits — no need to wait for all participants.

### Request Body

```json
{
  "publicKey": "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"IrH3...\",\"y\":\"UvWx...\"}",
  "signature": "MEUC...",
  "timestamp": "2026-01-03T00:00:00Z"
}
```

### Responses

| Status | Description |
|---|---|
| 200 OK | Signature recorded; transitions to `parted` immediately |
| 400 | The participant's public key has no known signature suite (`Unsupported public key (no known signature suite)`), or a value does not fit the `signatureVersion` of the Propose |
| 401 | Signature verification failed |
| 403 Forbidden | Public key does not belong to a participant |
| 404 | Propose not found |
| 409 Conflict | Propose is not in `signed` state |

---

## Utility Endpoints

### GET /health — Health Check

Returns the server's operational status. Not versioned (no `/v1` prefix).

```
GET /health
```

**Response (200 OK)**

```json
{
  "status": "ok",
  "timestamp": "1711234567.0"
}
```

---

### GET /info — Server Info

Returns the protocol name, server version, the URLs of known peer nodes in the cluster, and the signature suites the server accepts. Not versioned (no `/v1` prefix).

```
GET /info
```

**Response (200 OK)**

```json
{
  "protocol": "wevo",
  "version": "0.2.0",
  "peers": ["https://node-b.example.com", "https://node-c.example.com"],
  "signatureSuites": ["p256-v1", "mldsa65-v1"]
}
```

`peers` is an empty array on single-node deployments.

A server without `signatureSuites` accepts `p256-v1` only. Ignore IDs you do not know.

---

## Inter-Node Sync Endpoints

These endpoints are used exclusively for node-to-node synchronization in multi-node deployments. They are not intended to be called by end-user clients.

Authentication: `Authorization: Bearer <SYNC_SECRET>` (required when `SYNC_SECRET` is set on the server).

### GET /v1/sync/proposes — Pull Updated Proposes

Returns proposes whose `updatedAt` is after the given timestamp, sorted by `updatedAt` ascending. Used by peer nodes to pull incremental updates. Supports pagination for initial full-sync of large datasets.

**Query Parameters**

| Parameter | Type | Required | Description |
|---|---|---|---|
| `after` | string | — | ISO8601 timestamp; returns proposes updated after this time. Omit to return all proposes (initial sync). |
| `limit` | integer | — | Page size (default: 500, max: 1000) |
| `offset` | integer | — | Number of records to skip (default: 0) |

**Request Example**

```
GET /v1/sync/proposes?after=2026-01-01T00:00:00Z&limit=500&offset=0
Authorization: Bearer <SYNC_SECRET>
```

**Response (200 OK)**

```json
[
  { /* ProposeResponse */ },
  { /* ProposeResponse */ }
]
```

Results are sorted by `updatedAt` ascending, then by `id`. When the response count is less than `limit`, the last page has been reached.

An update moves a record to the end of the list and shifts the others forward, so overlap consecutive pages when paging with `offset`.

| Status | Description |
|---|---|
| 200 OK | Array of ProposeResponse objects (may be empty) |
| 400 | Invalid `after` parameter format |
| 401 | Missing or invalid `Authorization` header (when `SYNC_SECRET` is set) |

---

### POST /v1/sync/proposes/batch — Push Propose Batch

Accepts an array of proposes and merges them into the local database. Each propose is upserted: existing fields are never overwritten with null, and signature fields are only written if currently null (append-only merge).

A batch holds at most 500 proposes and, like every request, at most 1 MB. A version 2 propose usually takes tens of KB, so fewer fit into a batch. One with 64 counterparties and all their signatures can exceed 1 MB by itself; this endpoint cannot take it, but `GET /v1/sync/proposes` returns it as usual. A record that breaks a rule is skipped without an error.

**Request Body**

```json
[
  { /* ProposeResponse */ },
  { /* ProposeResponse */ }
]
```

**Response**

| Status | Description |
|---|---|
| 200 OK | Batch accepted and merged |
| 400 | Invalid request body, or more than 500 proposes |
| 401 | Missing or invalid `Authorization` header (when `SYNC_SECRET` is set) |

---

## Rate Limiting

Rate limiting is applied to all endpoints.

| Header | Description |
|---|---|
| `X-RateLimit-Limit` | Maximum requests allowed (60/min) |
| `X-RateLimit-Remaining` | Remaining requests in current window |
| `X-RateLimit-Reset` | Unix timestamp when the limit resets |
| `Retry-After` | Seconds until retry is allowed (when limited) |

Response when limit is exceeded: **429 Too Many Requests**

---

## cURL Examples

### Create a Propose (2 counterparties)

```bash
CREATOR_JWK='{"crv":"P-256","kty":"EC","x":"IrH3...","y":"UvWx..."}'
COUNTERPARTY1_JWK='{"crv":"P-256","kty":"EC","x":"AbCd...","y":"EfGh..."}'
COUNTERPARTY2_JWK='{"crv":"P-256","kty":"EC","x":"IjKl...","y":"MnOp..."}'

curl -X POST http://localhost:8080/v1/proposes \
  -H "Content-Type: application/json" \
  -d "{
    \"proposeId\": \"550E8400-E29B-41D4-A716-446655440000\",
    \"contentHash\": \"abc123def456\",
    \"creatorPublicKey\": $CREATOR_JWK,
    \"creatorSignature\": \"MEUC...\",
    \"counterpartyPublicKeys\": [$COUNTERPARTY1_JWK, $COUNTERPARTY2_JWK],
    \"createdAt\": \"2026-01-01T00:00:00Z\"
  }"
```

### Sign (counterparty)

```bash
COUNTERPARTY_JWK='{"crv":"P-256","kty":"EC","x":"AbCd...","y":"EfGh..."}'

curl -X PATCH http://localhost:8080/v1/proposes/550E8400-E29B-41D4-A716-446655440000/sign \
  -H "Content-Type: application/json" \
  -d "{
    \"signerPublicKey\": $COUNTERPARTY_JWK,
    \"signature\": \"MEUC...\",
    \"timestamp\": \"2026-01-01T00:00:00Z\"
  }"
```

### Dissolve

```bash
CREATOR_JWK='{"crv":"P-256","kty":"EC","x":"IrH3...","y":"UvWx..."}'

curl -X DELETE http://localhost:8080/v1/proposes/550E8400-E29B-41D4-A716-446655440000 \
  -H "Content-Type: application/json" \
  -d "{
    \"publicKey\": $CREATOR_JWK,
    \"signature\": \"MEUC...\",
    \"timestamp\": \"2026-01-02T00:00:00Z\"
  }"
```

### Submit Honor Signature

```bash
CREATOR_JWK='{"crv":"P-256","kty":"EC","x":"IrH3...","y":"UvWx..."}'

curl -X PATCH http://localhost:8080/v1/proposes/550E8400-E29B-41D4-A716-446655440000/honor \
  -H "Content-Type: application/json" \
  -d "{
    \"publicKey\": $CREATOR_JWK,
    \"signature\": \"MEUC...\",
    \"timestamp\": \"2026-01-03T00:00:00Z\"
  }"
```

---

## Version

API Version: 1.0.0 (WevoSpace server version: 0.2.0)
Last updated: 2026-04-06
