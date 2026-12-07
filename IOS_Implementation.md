# iOS Clerk Plugin Implementation Guide

How the iOS engine in [`src/ios/EchoPlugin.swift`](src/ios/EchoPlugin.swift) works (plugin version 1.0.18 and later).

---

## Overview

The iOS engine calls the **Clerk Frontend API in native mode** the same way Clerk's official iOS SDK does:

- Every request goes to `https://<frontend-api-host>/v1/...?_is_native=true` with the header `x-mobile: 1`.
- Clerk identifies the device by a long-lived **device token**. The plugin sends it in the `Authorization` header and replaces it whenever Clerk returns a new one in the response's `Authorization` header (an empty value or a bare `Bearer` clears it).
- Requests use an ephemeral `URLSession` with cookies turned off. The plugin never reads or deletes WebView cookies or website data, so the OutSystems app's own login and local storage are untouched.
- There is no dev-browser (`__clerk_db_jwt`) handling: native mode does not need it.
- All Clerk actions run on one serial queue, so Keychain and network state never race.

```mermaid
graph TB
    JS["echo.js"] -->|cordova.exec| Swift["EchoPlugin.swift"]
    Swift <-->|device token, session id, user details| Keychain[("Shared Keychain<br/>service: CLERK_KEYCHAIN_SERVICE<br/>group: AppIDPrefix.CLERK_KEYCHAIN_GROUP")]
    Swift <-->|HTTPS, _is_native=true| FAPI["Clerk Frontend API"]
    Swift -->|ASWebAuthenticationSession| Portal["Clerk Account Portal"]
```

---

## Configuration

| Info.plist key | Plugin variable | Default (dev only) |
|---|---|---|
| `ClerkKeychainAccessGroup` | `CLERK_KEYCHAIN_GROUP` | `org.luvelo.dev.shared` |
| `ClerkKeychainService` | `CLERK_KEYCHAIN_SERVICE` | `com.luvelo.clerk.sharedservice` |

- The entitlement is written as `$(AppIdentifierPrefix)$CLERK_KEYCHAIN_GROUP`.
- At runtime the plugin reads the App ID prefix from the app's own default Keychain group, instead of assuming it equals the Team ID (Apple allows them to differ), and uses `<prefix>.<group>` explicitly on every Keychain call.
- If the group is missing from the entitlements, Keychain calls fail with `errSecMissingEntitlement`. The plugin then keeps the session private to the app and reports `sharedKeychainAvailable: false` from `initializeClerk`, `getKeychainAccessGroup` and `testConnection`.

### Keychain items

All items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (not restored to another device from a backup).

| Account key | Content |
|---|---|
| `clerk_device_token` | Clerk device token (the long-lived credential) |
| `clerk_publishable_key` | Publishable key. If `initializeClerk` gets a different key, the stored session and device token are cleared so two Clerk instances never mix. |
| `active_clerk_session_id` | Active session id (`sess_...`) |
| `active_clerk_user_id`, `active_clerk_first_name`, `active_clerk_last_name`, `active_clerk_email` | Cached user details, refreshed on every verified `getCurrentUser` |

Items from versions up to 1.0.17 (`active_clerk_session_jwt`, `clerk_dev_browser_jwt`) are deleted on `initializeClerk` and `signOut`.

---

## Actions

| Action | Clerk calls | Notes |
|---|---|---|
| `initializeClerk` | none | Validates the key and stores it in the shared Keychain. |
| `signInWithPassword` | `POST /v1/client` (first use only), `POST /v1/client/sign_ins`, `POST /v1/client/sessions/{id}/touch` | Form values are fully percent-encoded, so `+`, `&`, `=` and spaces in passwords and emails work. Passwords are not trimmed. A sign-in that is not `complete` (for example `needs_second_factor`) returns the error `sign_in_incomplete`. |
| `startHostedAuth` | `POST /v1/client/hosted_auth`, browser, `POST /v1/client` (`_method=GET`, nonce, PKCE verifier), `touch` | See below. |
| `getCurrentUser` | `GET /v1/client` | Signed in only if Clerk reports an active session (`verified: true`). If Clerk says the session is gone, local data is cleared. If Clerk is unreachable, cached data is returned with `offline: true, verified: false`. |
| `getToken` | `POST /v1/client/sessions/{id}/tokens[/template]` | Returns a fresh session JWT (about 60 s) for server verification. |
| `signOut` | `POST /v1/client/sessions/{id}/remove` | Deletes only this plugin's session items; the device token is kept. Signs out every app sharing the Keychain group. |
| `reloadFromSharedStorage` | none | Reports whether the shared session id changed since the last call. Call `getCurrentUser` to verify it with Clerk. |
| `testConnection` | `GET /v1/environment` | Checks the Frontend API for the publishable key. |
| `getKeychainAccessGroup` | none | Returns the expanded access group, service and `sharedKeychainAvailable`. |

---

## Hosted authentication

```mermaid
sequenceDiagram
    autonumber
    participant JS as echo.js
    participant Swift as EchoPlugin.swift
    participant FAPI as Clerk Frontend API
    participant Web as ASWebAuthenticationSession
    participant Keychain as Shared Keychain

    JS->>Swift: startHostedAuth({ mode })
    Swift->>Swift: PKCE verifier + S256 challenge, random state
    Swift->>FAPI: POST /v1/client/hosted_auth (redirect_url=<bundleId>://callback, code_challenge, state, mode)
    alt error signed_out
        Swift->>FAPI: GET /v1/client, then retry once
    end
    FAPI-->>Swift: Account Portal URL
    Swift->>Web: open URL, catch scheme <bundleId>
    Web-->>Swift: <bundleId>://callback?state&rotating_token_nonce&created_session_id
    Swift->>Swift: callback must match the redirect URL; state is required and must match
    Swift->>FAPI: POST /v1/client (_method=GET, rotating_token_nonce, code_verifier)
    FAPI-->>Swift: client containing created_session_id
    Swift->>FAPI: POST /v1/client/sessions/{id}/touch
    Swift->>Keychain: session id + user details
    Swift-->>JS: { status: "success", sessionId, userId, email, firstName, lastName }
```

- The redirect URL is `<bundleId>://callback`. `ASWebAuthenticationSession` catches it without a URL scheme in Info.plist. On production instances Clerk checks it against the bundle ID registered on the dashboard's **Native applications** page.
- Only one hosted auth can run at a time (`hosted_auth_in_progress`).
- If the user closes the sheet, the error callback gets `{ status: "cancelled" }`.
