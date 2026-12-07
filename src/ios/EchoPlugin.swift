import Foundation
import Security
import UIKit
import AuthenticationServices
import CommonCrypto

/**
 * Clerk Cordova plugin for iOS.
 *
 * Talks to the Clerk Frontend API in native mode (`_is_native=true`) the same way Clerk's
 * official iOS SDK does: a long-lived *device token* is sent in the `Authorization` header
 * and replaced whenever Clerk returns a new one. No cookies and no dev-browser token are used.
 *
 * The device token, the publishable key and the active session details are stored in a
 * Keychain access group that sibling apps from the same Apple Developer Team share, so
 * one sign-in is visible to every app in the group.
 *
 * Configuration (Info.plist, written by plugin.xml from the plugin variables):
 *   ClerkKeychainAccessGroup  - access group without the App ID prefix (CLERK_KEYCHAIN_GROUP)
 *   ClerkKeychainService      - Keychain service name shared by all apps (CLERK_KEYCHAIN_SERVICE)
 */
@objc(EchoPlugin)
class EchoPlugin: CDVPlugin {

    private static let TAG = "EchoPlugin"
    private static let DEFAULT_KEYCHAIN_SERVICE = "com.luvelo.clerk.sharedservice"
    private static let DEFAULT_KEYCHAIN_GROUP = "org.luvelo.dev.shared"
    private static let NETWORK_TIMEOUT: TimeInterval = 15

    private enum Key {
        static let deviceToken = "clerk_device_token"
        static let publishableKey = "clerk_publishable_key"
        static let sessionId = "active_clerk_session_id"
        static let userId = "active_clerk_user_id"
        static let firstName = "active_clerk_first_name"
        static let lastName = "active_clerk_last_name"
        static let email = "active_clerk_email"
        /// Keys written by plugin versions <= 1.0.17. Removed on initialize and sign-out.
        static let legacy = ["active_clerk_session_jwt", "clerk_dev_browser_jwt"]
        static let session = [sessionId, userId, firstName, lastName, email]
    }

    /// Every Clerk action runs on this serial queue, so Keychain and network state never race.
    private let workQueue = DispatchQueue(label: "com.luvelo.clerk.plugin")

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = EchoPlugin.NETWORK_TIMEOUT
        return URLSession(configuration: config)
    }()

    private var publishableKey = ""
    private var lastKnownSessionId = ""
    private var authSession: ASWebAuthenticationSession?
    private var hostedAuthInFlight = false
    private var sharedKeychainAvailable = true

    private lazy var keychainService: String =
        EchoPlugin.infoString("ClerkKeychainService") ?? EchoPlugin.DEFAULT_KEYCHAIN_SERVICE

    private lazy var configuredAccessGroup: String =
        EchoPlugin.infoString("ClerkKeychainAccessGroup") ?? EchoPlugin.DEFAULT_KEYCHAIN_GROUP

    /// Fully expanded access group, e.g. "ABCDE12345.com.example.clerk.shared".
    private lazy var keychainAccessGroup: String? = {
        let configured = self.configuredAccessGroup
        guard let prefix = self.appIdentifierPrefix() else {
            NSLog("[\(EchoPlugin.TAG)] Could not determine App ID prefix; Keychain items stay private to this app.")
            return nil
        }
        if configured.hasPrefix(prefix + ".") { return configured }
        return "\(prefix).\(configured)"
    }()

    // MARK: - Small helpers

    private static func infoString(_ key: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unsubstituted "$VARIABLE" means the plugin variable was not set.
        if value.isEmpty || value.hasPrefix("$") { return nil }
        return value
    }

    private func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func ok(_ command: CDVInvokedUrlCommand, _ payload: [String: Any]) {
        var body = payload
        body["platform"] = "ios"
        self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_OK, messageAs: body), callbackId: command.callbackId)
    }

    private func fail(_ command: CDVInvokedUrlCommand, _ code: String, _ message: String, _ extra: [String: Any] = [:]) {
        var body: [String: Any] = [
            "status": "error",
            "errorCode": code,
            "message": message,
            "error": message,
            "platform": "ios"
        ]
        for (k, v) in extra { body[k] = v }
        self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: body), callbackId: command.callbackId)
    }

    private func cancelled(_ command: CDVInvokedUrlCommand) {
        let body: [String: Any] = [
            "status": "cancelled",
            "message": "User cancelled authentication",
            "platform": "ios"
        ]
        self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: body), callbackId: command.callbackId)
    }

    /// RFC 3986 form encoding: only unreserved ASCII characters stay as they are,
    /// so "+", "&", "=", spaces and non-ASCII characters in passwords/emails survive.
    private static let formAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private func formEncode(_ params: [String: String]) -> String {
        return params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: EchoPlugin.formAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: EchoPlugin.formAllowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private func pathSegment(_ value: String) -> String {
        return value.addingPercentEncoding(withAllowedCharacters: EchoPlugin.formAllowed) ?? value
    }

    // MARK: - Keychain

    /// Reads the App ID prefix from this app's own default Keychain access group,
    /// rather than assuming it equals the Team ID (Apple allows them to differ).
    private func appIdentifierPrefix() -> String? {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(keychainService).probe",
            kSecAttrAccount as String: "app_identifier_prefix_probe"
        ]
        var query = probe
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            var add = probe
            add[kSecValueData as String] = Data()
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &result)
        }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let prefix = group.components(separatedBy: ".").first,
              !prefix.isEmpty else {
            return nil
        }
        return prefix
    }

    private func keychainQuery(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key
        ]
        if sharedKeychainAvailable, let group = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    private func kcSet(_ key: String, _ value: String) {
        guard !value.isEmpty, let data = value.data(using: .utf8) else {
            kcDelete(key)
            return
        }
        let query = keychainQuery(key)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (k, v) in attributes { add[k] = v }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status == errSecMissingEntitlement && sharedKeychainAvailable && keychainAccessGroup != nil {
            NSLog("[\(EchoPlugin.TAG)] Keychain access group \(keychainAccessGroup ?? "") is not in this app's entitlements. Session will NOT be shared with sibling apps.")
            sharedKeychainAvailable = false
            kcSet(key, value)
            return
        }
        if status != errSecSuccess {
            NSLog("[\(EchoPlugin.TAG)] Keychain write failed for \(key): \(status)")
        }
    }

    private func kcGet(_ key: String) -> String? {
        var query = keychainQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecMissingEntitlement && sharedKeychainAvailable && keychainAccessGroup != nil {
            sharedKeychainAvailable = false
            return kcGet(key)
        }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            return nil
        }
        return value
    }

    private func kcDelete(_ key: String) {
        SecItemDelete(keychainQuery(key) as CFDictionary)
    }

    private func clearLocalSession() {
        for key in Key.session + Key.legacy { kcDelete(key) }
        lastKnownSessionId = ""
    }

    // MARK: - Publishable key & Frontend API host

    private func currentPublishableKey() -> String {
        if !publishableKey.isEmpty { return publishableKey }
        let stored = kcGet(Key.publishableKey) ?? ""
        publishableKey = stored
        return stored
    }

    /// Decodes the Frontend API host from "pk_test_<base64(host$)>" / "pk_live_<base64(host$)>".
    private func frontendApiHost(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded: Substring
        if trimmed.hasPrefix("pk_test_") {
            encoded = trimmed.dropFirst("pk_test_".count)
        } else if trimmed.hasPrefix("pk_live_") {
            encoded = trimmed.dropFirst("pk_live_".count)
        } else {
            return nil
        }
        var base64 = String(encoded)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        let host = decoded.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !host.contains("/"), !host.contains(" ") else { return nil }
        return host
    }

    // MARK: - Clerk Frontend API client

    private struct ApiResult {
        let json: [String: Any]?
        let status: Int
        let networkError: String?

        var errors: [[String: Any]] { json?["errors"] as? [[String: Any]] ?? [] }
        var errorCode: String? { errors.first?["code"] as? String }
        var errorMessage: String? {
            guard let first = errors.first else { return nil }
            return first["long_message"] as? String ?? first["message"] as? String
        }
        var isSuccess: Bool { networkError == nil && (200..<300).contains(status) && errors.isEmpty }
        /// No usable answer from Clerk (offline, timeout, 5xx, rate limited).
        var isUnreachable: Bool { networkError != nil || status == 0 || status == 429 || status >= 500 }
    }

    private func applyDeviceTokenHeader(_ response: HTTPURLResponse) {
        var header: String?
        for (name, value) in response.allHeaderFields {
            if "\(name)".lowercased() == "authorization" {
                header = value as? String
                break
            }
        }
        guard let raw = header else { return }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty || token.caseInsensitiveCompare("Bearer") == .orderedSame {
            kcDelete(Key.deviceToken)
        } else {
            kcSet(Key.deviceToken, token)
        }
    }

    /// Synchronous Frontend API call. Must be called from `workQueue`, never the main thread.
    private func fapi(_ method: String, _ path: String, params: [String: String]? = nil, publishableKeyOverride: String? = nil) -> ApiResult {
        let key = publishableKeyOverride ?? currentPublishableKey()
        guard let host = frontendApiHost(key) else {
            return ApiResult(json: nil, status: 0, networkError: "Clerk publishable key is missing or invalid. Call initializeClerk(publishableKey) first.")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.percentEncodedPath = path
        components.queryItems = [URLQueryItem(name: "_is_native", value: "true")]
        guard let url = components.url else {
            return ApiResult(json: nil, status: 0, networkError: "Invalid Clerk URL for path \(path)")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: EchoPlugin.NETWORK_TIMEOUT)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "x-mobile")
        if let bundleId = Bundle.main.bundleIdentifier {
            request.setValue(bundleId, forHTTPHeaderField: "x-bundle-id")
        }
        if let deviceToken = kcGet(Key.deviceToken) {
            request.setValue(deviceToken, forHTTPHeaderField: "Authorization")
        }
        if let params = params {
            request.httpBody = formEncode(params).data(using: .utf8)
        }

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        var responseError: Error?
        let task = urlSession.dataTask(with: request) { data, response, error in
            responseData = data
            httpResponse = response as? HTTPURLResponse
            responseError = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + EchoPlugin.NETWORK_TIMEOUT + 5) == .timedOut {
            task.cancel()
            return ApiResult(json: nil, status: 0, networkError: "Request to Clerk timed out.")
        }

        // Clerk rotates the device token through the response's Authorization header.
        if let http = httpResponse {
            applyDeviceTokenHeader(http)
        }
        var json: [String: Any]?
        if let data = responseData, !data.isEmpty {
            json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        return ApiResult(json: json, status: httpResponse?.statusCode ?? 0, networkError: responseError?.localizedDescription)
    }

    // MARK: - Session helpers

    /// The client object from a response: `client` for most calls, `response` for GET /v1/client.
    private func clientObject(_ r: ApiResult) -> [String: Any]? {
        if let client = r.json?["client"] as? [String: Any] { return client }
        if let response = r.json?["response"] as? [String: Any], (response["object"] as? String) == "client" {
            return response
        }
        return nil
    }

    private func activeSession(in client: [String: Any], preferredId: String?) -> [String: Any]? {
        let sessions = client["sessions"] as? [[String: Any]] ?? []
        let ids = [preferredId, client["last_active_session_id"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        for id in ids {
            if let session = sessions.first(where: { ($0["id"] as? String) == id && ($0["status"] as? String) == "active" }) {
                return session
            }
        }
        return nil
    }

    private func userInfo(_ session: [String: Any]) -> (userId: String, firstName: String, lastName: String, email: String) {
        if let user = session["user"] as? [String: Any] {
            var email = ""
            let emails = user["email_addresses"] as? [[String: Any]] ?? []
            let primaryId = user["primary_email_address_id"] as? String
            if let primary = emails.first(where: { ($0["id"] as? String) == primaryId }) ?? emails.first {
                email = primary["email_address"] as? String ?? ""
            }
            return (user["id"] as? String ?? "", user["first_name"] as? String ?? "", user["last_name"] as? String ?? "", email)
        }
        let pub = session["public_user_data"] as? [String: Any] ?? [:]
        return (pub["user_id"] as? String ?? "", pub["first_name"] as? String ?? "", pub["last_name"] as? String ?? "", pub["identifier"] as? String ?? "")
    }

    /// Saves the session to the shared Keychain and returns the JS payload for it.
    private func persist(_ session: [String: Any], message: String) -> [String: Any] {
        let sessionId = session["id"] as? String ?? ""
        let user = userInfo(session)
        kcSet(Key.sessionId, sessionId)
        kcSet(Key.userId, user.userId)
        kcSet(Key.firstName, user.firstName)
        kcSet(Key.lastName, user.lastName)
        kcSet(Key.email, user.email)
        lastKnownSessionId = sessionId
        return [
            "status": "success",
            "message": message,
            "isSignedIn": true,
            "sessionId": sessionId,
            "userId": user.userId,
            "firstName": user.firstName,
            "lastName": user.lastName,
            "email": user.email
        ]
    }

    /// Creates a Clerk client (and so a device token) on first use.
    private func ensureClient() -> ApiResult? {
        if kcGet(Key.deviceToken) != nil { return nil }
        let r = fapi("POST", "/v1/client", params: [:])
        return r.networkError != nil ? r : nil
    }

    /// Makes the session the active one (same call as the official SDK's setActive).
    private func activate(_ sessionId: String) -> ApiResult {
        return fapi("POST", "/v1/client/sessions/\(pathSegment(sessionId))/touch",
                    params: ["active_organization_id": "", "intent": "select_org"])
    }

    // MARK: - Plugin actions: utilities

    @objc(echo:)
    func echo(command: CDVInvokedUrlCommand) {
        let message = command.argument(at: 0) as? String ?? ""
        let pluginResult = !message.isEmpty
            ? CDVPluginResult(status: CDVCommandStatus_OK, messageAs: message)
            : CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: "Expected one non-empty string argument.")
        self.commandDelegate!.send(pluginResult, callbackId: command.callbackId)
    }

    @objc(echoAsync:)
    func echoAsync(command: CDVInvokedUrlCommand) {
        self.commandDelegate!.run(inBackground: {
            let message = command.argument(at: 0) as? String ?? ""
            if !message.isEmpty {
                let response: [String: Any] = [
                    "status": "success",
                    "message": message,
                    "timestamp": self.now(),
                    "language": "Swift"
                ]
                self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_OK, messageAs: response), callbackId: command.callbackId)
            } else {
                self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: "Expected one non-empty string argument."), callbackId: command.callbackId)
            }
        })
    }

    @objc(add:)
    func add(command: CDVInvokedUrlCommand) {
        guard let arg1 = command.argument(at: 0), let arg2 = command.argument(at: 1) else {
            self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: "Expected two valid numeric arguments."), callbackId: command.callbackId)
            return
        }
        let num1: Double = (arg1 as? NSNumber)?.doubleValue ?? (Double(arg1 as? String ?? "") ?? Double.nan)
        let num2: Double = (arg2 as? NSNumber)?.doubleValue ?? (Double(arg2 as? String ?? "") ?? Double.nan)
        if num1.isNaN || num2.isNaN {
            self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_ERROR, messageAs: "Expected two valid numeric arguments."), callbackId: command.callbackId)
            return
        }
        let response: [String: Any] = ["num1": num1, "num2": num2, "sum": num1 + num2, "platform": "ios", "language": "Swift"]
        self.commandDelegate!.send(CDVPluginResult(status: CDVCommandStatus_OK, messageAs: response), callbackId: command.callbackId)
    }

    // MARK: - Plugin actions: Clerk

    @objc(checkClerk:)
    func checkClerk(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let argKey = (command.argument(at: 0) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = argKey.isEmpty ? self.currentPublishableKey() : argKey
            let host = self.frontendApiHost(key)
            var response: [String: Any] = [
                "status": "success",
                "sdkAvailable": true,
                "initialized": host != nil,
                "message": host != nil ? "Clerk iOS bridge is ready." : "Clerk iOS bridge is present but not initialized.",
                "timestamp": self.now()
            ]
            if let host = host { response["frontendApiHost"] = host }
            self.ok(command, response)
        }
    }

    @objc(initializeClerk:)
    func initializeClerk(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let key = (command.argument(at: 0) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let enableSharedSessionSync = command.argument(at: 1) as? Bool ?? true
            guard !key.isEmpty else {
                self.fail(command, "invalid_argument", "Expected a non-empty publishableKey string argument.")
                return
            }
            guard let host = self.frontendApiHost(key) else {
                self.fail(command, "invalid_publishable_key", "The publishable key is not a valid Clerk pk_test_/pk_live_ key.")
                return
            }

            // A different Clerk instance must never reuse another instance's device token or session.
            if let stored = self.kcGet(Key.publishableKey), stored != key {
                NSLog("[\(EchoPlugin.TAG)] Publishable key changed; clearing the stored Clerk session.")
                self.clearLocalSession()
                self.kcDelete(Key.deviceToken)
            }
            for legacy in Key.legacy { self.kcDelete(legacy) }

            self.publishableKey = key
            self.kcSet(Key.publishableKey, key)
            self.lastKnownSessionId = self.kcGet(Key.sessionId) ?? ""

            self.ok(command, [
                "status": "success",
                "message": "Clerk configured on iOS.",
                "publishableKey": key,
                "frontendApiHost": host,
                "sharedSessionSyncEnabled": enableSharedSessionSync,
                "keychainAccessGroup": self.keychainAccessGroup ?? "",
                "sharedKeychainAvailable": self.sharedKeychainAvailable && self.keychainAccessGroup != nil,
                "timestamp": self.now()
            ])
        }
    }

    @objc(signInWithPassword:)
    func signInWithPassword(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let identifier = (command.argument(at: 0) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Passwords are sent exactly as typed: leading/trailing spaces can be part of them.
            let password = command.argument(at: 1) as? String ?? ""
            guard !identifier.isEmpty, !password.isEmpty else {
                self.fail(command, "invalid_argument", "Expected non-empty identifier and password arguments.")
                return
            }

            if let failed = self.ensureClient(), let networkError = failed.networkError {
                self.fail(command, "network_error", networkError)
                return
            }
            let r = self.fapi("POST", "/v1/client/sign_ins",
                              params: ["strategy": "password", "identifier": identifier, "password": password])
            if let networkError = r.networkError {
                self.fail(command, "network_error", networkError)
                return
            }
            if !r.errors.isEmpty {
                self.fail(command, r.errorCode ?? "authentication_failed", r.errorMessage ?? "Sign in failed")
                return
            }
            guard let signIn = r.json?["response"] as? [String: Any] else {
                self.fail(command, "connection_failed", "Unexpected response from Clerk (HTTP \(r.status)).")
                return
            }

            let signInStatus = signIn["status"] as? String ?? ""
            let signInId = signIn["id"] as? String ?? ""
            guard signInStatus == "complete",
                  let createdSessionId = signIn["created_session_id"] as? String, !createdSessionId.isEmpty else {
                self.fail(command, "sign_in_incomplete",
                          "Sign-in needs another step (\(signInStatus)). Use startHostedAuth for accounts with MFA or SSO.",
                          ["signInStatus": signInStatus.uppercased(), "signInId": signInId])
                return
            }

            let touched = self.activate(createdSessionId)
            let client = self.clientObject(touched) ?? self.clientObject(r) ?? [:]
            guard let session = self.activeSession(in: client, preferredId: createdSessionId) else {
                self.fail(command, "session_not_active", "Clerk did not return an active session after sign-in.")
                return
            }

            var payload = self.persist(session, message: "Sign in successful")
            payload["identifier"] = identifier
            payload["signInId"] = signInId
            payload["signInStatus"] = "COMPLETE"
            payload["createdSessionId"] = payload["sessionId"]
            self.ok(command, payload)
        }
    }

    @objc(getCurrentUser:)
    func getCurrentUser(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let storedSessionId = self.kcGet(Key.sessionId) ?? ""
            let signedOut: [String: Any] = [
                "status": "success",
                "isSignedIn": false,
                "message": "No active signed-in user session found."
            ]

            if self.kcGet(Key.deviceToken) == nil || self.frontendApiHost(self.currentPublishableKey()) == nil {
                if !storedSessionId.isEmpty { self.clearLocalSession() }
                self.ok(command, signedOut)
                return
            }

            let r = self.fapi("GET", "/v1/client")
            if r.isUnreachable {
                // Offline: report the cached user, flagged as not verified with Clerk.
                guard !storedSessionId.isEmpty else {
                    self.ok(command, signedOut)
                    return
                }
                self.ok(command, [
                    "status": "success",
                    "isSignedIn": true,
                    "verified": false,
                    "offline": true,
                    "message": "Clerk is unreachable; returning the cached session.",
                    "sessionId": storedSessionId,
                    "userId": self.kcGet(Key.userId) ?? "",
                    "firstName": self.kcGet(Key.firstName) ?? "",
                    "lastName": self.kcGet(Key.lastName) ?? "",
                    "email": self.kcGet(Key.email) ?? ""
                ])
                return
            }

            if let client = self.clientObject(r), let session = self.activeSession(in: client, preferredId: storedSessionId) {
                var payload = self.persist(session, message: "Active session verified with Clerk.")
                payload["verified"] = true
                self.ok(command, payload)
            } else {
                // Clerk says there is no active session (expired, revoked or signed out elsewhere).
                self.clearLocalSession()
                self.ok(command, signedOut)
            }
        }
    }

    @objc(getToken:)
    func getToken(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let template = (command.argument(at: 0) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let sessionId = self.kcGet(Key.sessionId) ?? ""
            guard !sessionId.isEmpty else {
                self.fail(command, "not_signed_in", "No active Clerk session. Sign in first.")
                return
            }
            var path = "/v1/client/sessions/\(self.pathSegment(sessionId))/tokens"
            if !template.isEmpty { path += "/\(self.pathSegment(template))" }

            let r = self.fapi("POST", path)
            if let networkError = r.networkError {
                self.fail(command, "network_error", networkError)
                return
            }
            guard r.isSuccess, let jwt = r.json?["jwt"] as? String, !jwt.isEmpty else {
                if r.status == 401 || r.status == 404 { self.clearLocalSession() }
                self.fail(command, r.errorCode ?? "token_failed", r.errorMessage ?? "Could not get a session token (HTTP \(r.status)).")
                return
            }
            self.ok(command, ["status": "success", "token": jwt, "sessionId": sessionId])
        }
    }

    @objc(signOut:)
    func signOut(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let sessionId = self.kcGet(Key.sessionId) ?? ""
            var serverRevoked = false
            if !sessionId.isEmpty && self.kcGet(Key.deviceToken) != nil {
                let r = self.fapi("POST", "/v1/client/sessions/\(self.pathSegment(sessionId))/remove")
                serverRevoked = r.isSuccess
            }
            // Only this plugin's own Keychain items are removed. WebView cookies and
            // storage (including OutSystems' own login) are not touched.
            self.clearLocalSession()
            self.ok(command, [
                "status": "success",
                "message": "Signed out successfully",
                "serverRevoked": serverRevoked
            ])
        }
    }

    @objc(reloadFromSharedStorage:)
    func reloadFromSharedStorage(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let sessionId = self.kcGet(Key.sessionId) ?? ""
            let changed = sessionId != self.lastKnownSessionId
            self.lastKnownSessionId = sessionId
            self.ok(command, [
                "status": "success",
                "stateChanged": changed,
                "hasSession": !sessionId.isEmpty,
                "sessionId": sessionId,
                "message": sessionId.isEmpty ? "No shared session found." : "Shared session found. Call getCurrentUser to verify it with Clerk."
            ])
        }
    }

    @objc(testConnection:)
    func testConnection(command: CDVInvokedUrlCommand) {
        workQueue.async {
            let argKey = (command.argument(at: 0) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = argKey.isEmpty ? self.currentPublishableKey() : argKey
            let host = self.frontendApiHost(key)
            var diagnostics: [String: Any] = [
                "platform": "ios",
                "sdkAvailable": true,
                "isSDKInitialized": host != nil,
                "frontendApiHost": host ?? "",
                "deviceTokenPresent": self.kcGet(Key.deviceToken) != nil,
                "keychainAccessGroup": self.keychainAccessGroup ?? "",
                "sharedKeychainAvailable": self.sharedKeychainAvailable && self.keychainAccessGroup != nil
            ]
            var reachable = false
            if host != nil {
                let r = self.fapi("GET", "/v1/environment", publishableKeyOverride: key)
                reachable = r.status > 0
                diagnostics["httpResponseCode"] = r.status
                diagnostics["environmentOk"] = r.isSuccess
                if let networkError = r.networkError { diagnostics["networkError"] = networkError }
                if let message = r.errorMessage { diagnostics["clerkError"] = message }
            }
            diagnostics["networkReachable"] = reachable
            self.ok(command, [
                "status": (reachable && host != nil) ? "success" : "warning",
                "message": "Connection diagnostic executed against the Clerk Frontend API.",
                "diagnostics": diagnostics,
                "timestamp": self.now()
            ])
        }
    }

    @objc(getKeychainAccessGroup:)
    func getKeychainAccessGroup(command: CDVInvokedUrlCommand) {
        workQueue.async {
            self.ok(command, [
                "status": "success",
                "accessGroup": self.keychainAccessGroup ?? "",
                "configuredAccessGroup": self.configuredAccessGroup,
                "service": self.keychainService,
                "sharedKeychainAvailable": self.sharedKeychainAvailable && self.keychainAccessGroup != nil
            ])
        }
    }

    // MARK: - Hosted authentication (Account Portal + PKCE)

    private func randomBase64Url(_ count: Int) -> String? {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { return nil }
        return base64Url(Data(bytes))
    }

    private func base64Url(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func sha256(_ data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            if let address = buffer.baseAddress {
                _ = CC_SHA256(address, CC_LONG(data.count), &hash)
            }
        }
        return Data(hash)
    }

    @objc(startHostedAuth:)
    func startHostedAuth(command: CDVInvokedUrlCommand) {
        workQueue.async {
            guard !self.hostedAuthInFlight else {
                self.fail(command, "hosted_auth_in_progress", "A hosted authentication session is already in progress.")
                return
            }
            guard self.frontendApiHost(self.currentPublishableKey()) != nil else {
                self.fail(command, "clerk_not_initialized", "Clerk publishable key is missing or invalid. Call initializeClerk(publishableKey) first.")
                return
            }
            guard let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty else {
                self.fail(command, "invalid_bundle_id", "The app has no bundle identifier.")
                return
            }
            guard let verifier = self.randomBase64Url(32), let state = self.randomBase64Url(16) else {
                self.fail(command, "crypto_error", "Could not generate secure random data.")
                return
            }

            let modeArg = (command.argument(at: 0) as? String ?? "sign_in").lowercased()
            let mode = modeArg.contains("up") ? "sign-up" : "sign-in"
            let redirectUrl = "\(bundleId)://callback"
            let challenge = self.base64Url(self.sha256(Data(verifier.utf8)))
            let params = [
                "redirect_url": redirectUrl,
                "code_challenge": challenge,
                "state": state,
                "mode": mode
            ]

            if let failed = self.ensureClient(), let networkError = failed.networkError {
                self.fail(command, "network_error", networkError)
                return
            }
            var r = self.fapi("POST", "/v1/client/hosted_auth", params: params)
            if r.errorCode == "signed_out" {
                // Reconcile an abandoned hand-off, then retry once (same as the official SDK).
                _ = self.fapi("GET", "/v1/client")
                r = self.fapi("POST", "/v1/client/hosted_auth", params: params)
            }
            if let networkError = r.networkError {
                self.fail(command, "network_error", networkError)
                return
            }
            guard let resource = r.json?["response"] as? [String: Any],
                  let urlString = resource["url"] as? String,
                  let authUrl = URL(string: urlString),
                  authUrl.scheme?.lowercased() == "https" else {
                self.fail(command, r.errorCode ?? "hosted_auth_init_failed",
                          "Failed to start hosted auth: \(r.errorMessage ?? "Clerk did not return an Account Portal URL (HTTP \(r.status)).")")
                return
            }

            self.hostedAuthInFlight = true
            DispatchQueue.main.async {
                self.launchWebAuthSession(authUrl: authUrl, redirectUrl: redirectUrl, state: state, verifier: verifier, command: command)
            }
        }
    }

    private func launchWebAuthSession(authUrl: URL, redirectUrl: String, state: String, verifier: String, command: CDVInvokedUrlCommand) {
        guard let redirect = URLComponents(string: redirectUrl), let scheme = redirect.scheme else {
            workQueue.async {
                self.hostedAuthInFlight = false
                self.fail(command, "invalid_redirect", "Invalid redirect URL \(redirectUrl)")
            }
            return
        }

        let session = ASWebAuthenticationSession(url: authUrl, callbackURLScheme: scheme) { callbackURL, error in
            self.authSession = nil
            self.workQueue.async {
                self.hostedAuthInFlight = false
                if let error = error {
                    let nsError = error as NSError
                    if nsError.domain == ASWebAuthenticationSessionErrorDomain,
                       nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        self.cancelled(command)
                    } else {
                        self.fail(command, "hosted_auth_failed", error.localizedDescription)
                    }
                    return
                }
                guard let callbackURL = callbackURL else {
                    self.fail(command, "no_callback_url", "Authentication finished without a callback URL.")
                    return
                }
                self.completeHostedAuth(callbackURL: callbackURL, redirect: redirect, state: state, verifier: verifier, command: command)
            }
        }
        if #available(iOS 13.0, *) {
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
        }
        authSession = session
        if !session.start() {
            authSession = nil
            workQueue.async {
                self.hostedAuthInFlight = false
                self.fail(command, "hosted_auth_failed", "Could not open the sign-in browser.")
            }
        }
    }

    /// Runs on `workQueue`.
    private func completeHostedAuth(callbackURL: URL, redirect: URLComponents, state: String, verifier: String, command: CDVInvokedUrlCommand) {
        guard let callback = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              callback.scheme?.lowercased() == redirect.scheme?.lowercased(),
              callback.host?.lowercased() == redirect.host?.lowercased(),
              callback.path == redirect.path else {
            fail(command, "invalid_callback", "Hosted auth callback did not match the expected redirect URL.")
            return
        }

        let items = callback.queryItems ?? []
        func single(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            guard matches.count == 1, let value = matches[0].value, !value.isEmpty else { return nil }
            return value
        }

        // The state is required and must match, otherwise the callback is rejected (CSRF protection).
        guard let callbackState = single("state"), callbackState == state else {
            fail(command, "state_mismatch", "Hosted auth callback state was missing or did not match.")
            return
        }
        guard let nonce = single("rotating_token_nonce") else {
            fail(command, "invalid_callback", "Hosted auth callback did not include a rotating token nonce.")
            return
        }
        guard let createdSessionId = single("created_session_id") else {
            fail(command, "invalid_callback", "Hosted auth callback did not include the created session.")
            return
        }

        let redeemed = fapi("POST", "/v1/client",
                            params: ["_method": "GET", "rotating_token_nonce": nonce, "code_verifier": verifier])
        if let networkError = redeemed.networkError {
            fail(command, "network_error", networkError)
            return
        }
        guard redeemed.isSuccess,
              let redeemedClient = clientObject(redeemed),
              (redeemedClient["sessions"] as? [[String: Any]] ?? []).contains(where: { ($0["id"] as? String) == createdSessionId }) else {
            fail(command, redeemed.errorCode ?? "hosted_auth_redeem_failed",
                 redeemed.errorMessage ?? "Hosted auth completion did not include the created session.")
            return
        }

        let touched = activate(createdSessionId)
        let client = clientObject(touched) ?? redeemedClient
        guard let session = activeSession(in: client, preferredId: createdSessionId) else {
            fail(command, "session_not_active", "Hosted auth completed but the session is not active.")
            return
        }
        ok(command, persist(session, message: "Hosted authentication successful"))
    }
}

// MARK: - ASWebAuthenticationPresentationContextProviding

extension EchoPlugin: ASWebAuthenticationPresentationContextProviding {
    @available(iOS 12.0, *)
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let window = self.viewController?.view?.window {
            return window
        }
        if #available(iOS 13.0, *) {
            if let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) {
                return window
            }
        }
        return ASPresentationAnchor()
    }
}
