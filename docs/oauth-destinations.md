# OAuth drop destinations

Sign in to HomeOS once and you can send a screenshot to **Inbox** or a PDF to **Receipts**. Both use the same access token. Each has its own upload URL.

Laravel OS lists the destinations a token can write to in `drops.destinations` on the authenticated `GET /api/me` response. The list depends on the user's grants, permissions, enabled plugins and workspace policy. Older servers can return a single Inbox URL in `drops.endpoint`.

## Try it locally

To try both destinations without setting up a server, run the demo from the repository root.

```sh
node scripts/test-destinations.mjs
```

1. Copy the `http://127.0.0.1:<port>` address it prints.
2. In Dropmunk, open **Destinations** and choose **Connect a Server**. If you already have a connection, use **Add → Connect a Server…**.
3. Paste the address and click **Sign In…**. The demo automatically approves a fictional HomeOS account. It never asks for your credentials.
4. Hold **Option** while you release a small test file over the well. Choose **Receipts**. Try again with **Inbox**. The terminal prints the destination and byte count for each file. The demo discards the bytes.
5. Choose **Sign Out…** from the HomeOS menu, then press **Control-C** in the terminal.

The demo listens only on loopback. Use it for development only. You can run the same sign-in, ping, upload and revocation checks without opening the app with `swift test --filter DestinationReceiverTests`.

## Return the destinations

Dropmunk makes this request after sign-in and when you click **Refresh Destinations**.

```http
GET /api/me HTTP/1.1
Host: home.example.com
Authorization: Bearer <access_token>
Accept: application/json
```

Return `200 OK` with `Content-Type: application/json` and `Cache-Control: private, no-store`. Here's the HomeOS response used in Dropmunk's tests.

```json
{
  "user": { "id": 42, "name": "Alex", "email": "alex@example.com" },
  "workspace": { "name": "HomeOS", "url": "https://home.example.com" },
  "client": { "scopes": ["profile:read", "drops:write"] },
  "drops": {
    "endpoint": "https://home.example.com/api/drops",
    "max_bytes": 104857600,
    "default_destination_id": "inbox",
    "destinations": [
      {
        "id": "inbox",
        "name": "Inbox",
        "endpoint": "https://home.example.com/api/drops",
        "max_bytes": 104857600
      },
      {
        "id": "receipts",
        "name": "Receipts",
        "endpoint": "https://home.example.com/api/drops/receipts",
        "max_bytes": 10485760
      }
    ]
  }
}
```

A regular drop goes to the default. Hold **Option** when you release a file to choose a destination for that drop. Picking Receipts sends the file directly to `/api/drops/receipts`. The next regular drop still goes to Inbox.

### Fields

| Field | What to send |
| --- | --- |
| `user.id`, `workspace.id` | Stable strings or integers. Once you return an ID, keep returning it. Dropmunk checks these IDs on refresh, reconnect and retry. |
| `user.email`, `workspace.name` | Dropmunk can match older accounts by email until the server supplies a user ID. You can rename a workspace without breaking retries. |
| `drops.destinations` | An ordered array of up to 32 destinations this token can write to. Return `[]` when the user has lost access to all of them. |
| `drops.default_destination_id` | Optional. Must match a listed ID. If omitted, the first entry is the suggested default. The suggestion applies when setting up Dropmunk for the first time. |
| `destinations[].id` | A unique, stable ID within this account. Use 1–64 lowercase ASCII letters, digits, dots, hyphens or underscores. Reserve `inbox` for the original Inbox. Never reuse an ID for a different recipient. |
| `destinations[].name` | A short, single-line label, unique within the account regardless of case. Use 1–64 Unicode scalars with no surrounding whitespace or control characters. |
| `destinations[].endpoint` | An absolute URL on the signed-in server with a distinct path, up to 2,048 UTF-8 bytes. Use HTTPS with the same host and effective port. HTTP is allowed on loopback for development. Leave out credentials, query strings and fragments. |
| `destinations[].max_bytes` | Optional positive integer, in bytes. Applies to one upload, after zipping a folder. Omit it when the client doesn't need a size limit. Enforce the actual limit on the server. |
| `drops.endpoint`, `drops.max_bytes` | Compatibility fields for Inbox. If you include `drops.endpoint`, it must match the listed `inbox` URL. Omit both when this token can't write to Inbox. |

Dropmunk ignores unrelated fields, including `uploads` and `capabilities`. If you only return `drops.endpoint`, Dropmunk creates one destination named Inbox. As soon as you include `destinations`, the list is authoritative. A null list, a duplicate ID or path, a bad default, or a single invalid entry rejects the whole list. An empty list disables drops for that account.

## Ask for permission

Expose [authorization server metadata](https://www.rfc-editor.org/rfc/rfc8414.html#section-2) at `/.well-known/oauth-authorization-server`. Keep the issuer and all OAuth endpoints on the same origin as the server URL the user entered.

```json
{
  "issuer": "https://home.example.com",
  "authorization_endpoint": "https://home.example.com/oauth/authorize",
  "registration_endpoint": "https://home.example.com/oauth/register",
  "token_endpoint": "https://home.example.com/oauth/token",
  "revocation_endpoint": "https://home.example.com/oauth/revoke",
  "response_types_supported": ["code"],
  "grant_types_supported": ["authorization_code"],
  "code_challenge_methods_supported": ["S256"],
  "token_endpoint_auth_methods_supported": ["none"],
  "scopes_supported": ["profile:read", "drops:write", "inbox:drop"]
}
```

Laravel OS expands `drops:write` into individual destination choices on the consent screen. It stores the permissions the user approved and reports `drops:write` in the token response. The grant allows uploads to those destinations. It grants no read access to the files, Inbox contents, finance data or plugin APIs.

1. Accept [dynamic client registration](https://www.rfc-editor.org/rfc/rfc7591.html#section-3.1) with `client_name` and a single `redirect_uris` entry. Return a `client_id` for a public native client. The [loopback callback](https://www.rfc-editor.org/rfc/rfc8252.html#section-7.3) is `http://127.0.0.1:<port>/callback` with an ephemeral port.
2. Handle an authorization code request with [PKCE S256](https://www.rfc-editor.org/rfc/rfc7636.html#section-4.2). Dropmunk requests `drops:write profile:read` when you advertise `drops:write`. Otherwise it requests `inbox:drop profile:read` for compatibility. Return the original `state` with the code. If you send `iss`, it must match the issuer.
3. Verify the code, client, redirect URI and code verifier. Return `access_token`, `token_type: "Bearer"` and the space-separated granted `scope`. Dropmunk verifies both requested scopes before loading the profile.
4. Require `profile:read` for `GET /api/me`. List only destinations covered by the intersection of the token grant and the user's current permissions. Check both again on every upload, including at commit time for long transfers.

An existing `inbox:drop` grant covers Inbox only. Installing a receipts plugin must never expand that grant. After adding a destination, choose **Sign In Again…** to approve new access. **Refresh Destinations** reuses the existing token and can't expand its permissions.

## Accept a file

Dropmunk sends one POST per file. A folder becomes a ZIP. The body contains the raw bytes, with no multipart wrapper. A receipt upload looks like this.

```http
POST /api/drops/receipts HTTP/1.1
Host: home.example.com
Authorization: Bearer <access_token>
Idempotency-Key: 5d4d4e23-11e8-4209-8aa6-95e4386dca27
Content-Type: application/pdf
X-Drop-Filename: Coffee%20Shop.pdf
X-Drop-Size: 18432
X-Drop-SHA256: <lowercase hex digest of the body>

<18432 PDF bytes>
```

A retry sends the same `Idempotency-Key`, even after a restart. If the first response gets lost, the server may already have the file. Store the key with the delivery, scoped to the authenticated account and destination. For a duplicate with the same body, return the original success without processing the file again. Reject a reused key with a different digest. Older clients may omit this header.

Percent-decode the UTF-8 filename once, keeping literal plus signs. Treat it as a display name. Choose your own storage path, count the bytes as they arrive and check the digest before committing the file.

**Route by the URL.** Laravel OS uses `POST /api/drops` for Inbox and `POST /api/drops/{plugin}.{name}` for standalone plugin destinations. The demo uses `/api/drops/receipts`. Dropmunk uses the URL returned by the server for each destination and omits `X-Drop-Route`. Reject unknown destinations and never redirect an upload or fall back to Inbox.

**Test** sends `POST` to the same URL with the same authorization, `X-Drop-Ping: 1`, and a small JSON body containing `"ping": true`. Check the grant and return a 2xx response without creating a file or triggering any processing. A successful test also refreshes the account.

| Response | What Dropmunk does |
| --- | --- |
| `2xx` | Marks the file delivered. No response body is required. Return success only once you've accepted the file. |
| `401` | Pauses queued work using this account's rejected token. Offers **Sign In Again…**. |
| `403` with `WWW-Authenticate: Bearer error="insufficient_scope"` | Marks just that destination as denied. Other destinations on the account can still receive files. |
| `403` for another policy, `404`, `413`, other errors or a redirect | Reports a failed drop. The client never follows an upload redirect or resends the file automatically. |

On refresh, an expired session returns `401`. A `403` from `/api/me` warns the user that they need profile permission to refresh. They can still upload to authorized destinations. A transport error or a non-JSON response leaves the previous list intact. When a destination disappears or its URL changes, Dropmunk clears that default and refuses to send queued files to the replacement. Renaming a destination without changing its ID or URL keeps the user's choice.

## Test your server

1. Check that an Inbox-only token can send to Inbox and gets a denial at the Receipts URL. Verify that testing either URL creates nothing.
2. Check that an authorized Inbox appears in both response formats. A Receipts-only grant gets one array entry and no legacy endpoint.
3. Verify that discovery advertises `drops:write` and existing `inbox:drop` grants still work.
4. Sign in once, drop a screenshot into Inbox, then Option-drop a PDF into Receipts. Revoke Receipts and refresh. Inbox should still work, and retrying a failed receipt should never send it to Inbox.

Run the contract tests from the repository root with `swift test --filter DestinationTests`.
