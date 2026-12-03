/*
 * Copyright (C) 2026 Yubico.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *       http://www.apache.org/licenses/LICENSE-2.0
 */

import Flutter
import OSLog
import YubiKit

private let fidoLog = Logger(subsystem: "com.yubico.authenticator", category: "fido")

/// MethodChannel handler for the FIDO2 application.
///
/// Every call runs in one connection (one NFC tap) and returns the FIDO state,
/// plus the passkeys and fingerprints when a valid PIN is given. Dart keeps the PIN in memory.
/// A remembered read-only token, stored in Keychain, lists passkeys without the PIN.
@MainActor
final class FidoManager {
    static let channelName = "com.yubico.authenticator/fido"
    private static let methods: Set<String> = [
        "get", "unlock", "setPin", "deleteCredential", "enableEnterpriseAttestation", "reset",
        "registerFingerprint", "renameFingerprint", "deleteFingerprint",
    ]
    private let managementManager: ManagementManager
    private var channel: FlutterMethodChannel?
    private var enrollment: FidoEnrollment?

    init(managementManager: ManagementManager) {
        self.managementManager = managementManager
    }

    func register(with messenger: FlutterBinaryMessenger) {
        channel?.setMethodCallHandler(nil)
        let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        self.channel = channel
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        if call.method == "cancelRegisterFingerprint" {
            enrollment?.cancel()
            return result(nil)
        }
        guard Self.methods.contains(call.method) else {
            return result(FlutterMethodNotImplemented)
        }
        let method = call.method
        let args = call.arguments as? [String: Any] ?? [:]
        var enrollment: FidoEnrollment?
        if method == "registerFingerprint" {
            self.enrollment?.cancel()
            enrollment = FidoEnrollment { [weak self] event in
                await self?.sendFingerprintEvent(event)
            }
            self.enrollment = enrollment
        }
        Task { [enrollment] in
            do {
                let outcome = try await managementManager.runApplicationOperation(
                    expectedDevice: args["expectedDevice"],
                    capability: .fido2
                ) { connection, scpKeyParams in
                    try await FidoController.execute(
                        method,
                        args: args,
                        connection: connection,
                        scpKeyParams: scpKeyParams,
                        enrollment: enrollment
                    )
                }
                result(outcome.value)
            } catch {
                let flutterError = Self.flutterError(error)
                if flutterError.code != "cancelled" {
                    fidoLog.error("\(method, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                }
                result(flutterError)
            }
        }
    }

    private func sendFingerprintEvent(_ event: String) {
        channel?.invokeMethod("fingerprintEvent", arguments: event)
    }

    private static func flutterError(_ error: Error) -> FlutterError {
        if let sessionError = error as? CTAP2.SessionError {
            switch sessionError {
            case let .connectionError(connectionError, _):
                return flutterError(connectionError)
            case let .ctapError(ctapError, _):
                if let code = ctapCode(ctapError) {
                    // Same format as Android, decoded to CtapException in Dart.
                    return FlutterError(
                        code: "CtapException",
                        message: String(format: "com.yubico.yubikit.core.fido.CtapException: CTAP error: 0x%02x", code),
                        details: nil
                    )
                }
            default:
                break
            }
        }
        if let code = ManagementManager.sharedErrorCode(for: error) {
            return FlutterError(code: code, message: String(describing: error), details: nil)
        }
        return FlutterError(code: "fido_error", message: error.localizedDescription, details: nil)
    }

    private static func ctapCode(_ error: CTAP2.Error) -> UInt8? {
        switch error {
        case .keepaliveCancel: 0x2d
        case .userActionTimeout: 0x2f
        case .notAllowed: 0x30
        case .pinInvalid: 0x31
        case .pinBlocked: 0x32
        case .pinAuthInvalid: 0x33
        case .pinAuthBlocked: 0x34
        case .pinNotSet: 0x35
        case .pinPolicyViolation: 0x37
        case .actionTimeout: 0x3a
        default: nil
        }
    }
}

private enum FidoController {
    static func execute(
        _ method: String,
        args: [String: Any],
        connection: any SmartCardConnection,
        scpKeyParams: SCPKeyParams?,
        enrollment: FidoEnrollment?
    ) async throws -> String {
        let session = try await CTAP2.Session.makeSession(connection: connection, scpKeyParams: scpKeyParams)
        var pin = args["pin"] as? String
        var result: Any = NSNull()
        // Looked up first, since a reset or PIN change makes it unrecognizable.
        var remembered = try await FidoTokenStore.find(session)

        switch method {
        case "unlock":
            pin = try string("pin", args)
        case "setPin":
            let newPin = try string("newPin", args)
            do {
                if let currentPin = args["currentPin"] as? String {
                    try await session.changePin(from: currentPin, to: newPin)
                } else {
                    try await session.setPin(newPin)
                }
                pin = newPin
                result = ["success": true]
                try FidoTokenStore.delete(remembered)
                remembered = nil
            } catch {
                result = try await pinFailure(error, session: session)
            }
        case "reset":
            try await session.reset().value
            pin = nil
            try FidoTokenStore.delete(remembered)
            remembered = nil
        default:
            break
        }

        var info = try await session.getInfo()
        var token: CTAP2.Token?
        if let pin, info.options.clientPin == true {
            do {
                if method == "unlock", args["remember"] as? Bool == true, remembered == nil,
                   info.options.perCredMgmtRO == true {
                    remembered = try await FidoTokenStore.create(session, info: info, pin: pin)
                }
                token = try await makeToken(session, info: info, pin: pin)
                if method == "unlock" { result = ["success": true] }
            } catch {
                let failure = try await pinFailure(error, session: session)
                // A rejected remembered PIN leaves reads locked; Dart then forgets it.
                guard method == "get" || method == "unlock" else { throw error }
                result = failure
            }
        } else if method == "unlock" {
            throw FidoError.message("No FIDO PIN is set on this YubiKey")
        }

        switch method {
        case "deleteCredential":
            guard let token else { throw FidoError.message("Unlock FIDO before deleting passkeys") }
            guard let credentialId = parseHex(args["credentialId"]) else {
                throw FidoError.message("Invalid passkey ID")
            }
            let management = try await session.credentialManagement(token: token)
            try await management.deleteCredential(WebAuthn.CredentialDescriptor(id: credentialId))
            info = try await session.getInfo()
        case "enableEnterpriseAttestation":
            guard let token else { throw FidoError.message("Unlock FIDO before changing settings") }
            try await session.config(token: token).enableEnterpriseAttestation()
            info = try await session.getInfo()
        case "registerFingerprint", "renameFingerprint", "deleteFingerprint":
            guard let token else { throw FidoError.message("Unlock FIDO before managing fingerprints") }
            let bio = try await session.bioEnrollment(token: token)
            switch method {
            case "registerFingerprint":
                guard let enrollment else { throw FidoError.message("Missing fingerprint enrollment") }
                result = try await registerFingerprint(bio, name: args["name"] as? String, enrollment: enrollment)
            case "renameFingerprint":
                try await bio.setFriendlyName(try string("name", args), for: try templateId(args))
                result = ["success": true]
            default:
                try await bio.removeEnrollment(try templateId(args))
                result = ["success": true]
            }
            info = try await session.getInfo()
        default:
            break
        }

        var credentials: [[String: Any]]?
        if let readToken = token ?? remembered?.token, supportsCredentialManagement(info) {
            do {
                credentials = try await listCredentials(session, token: readToken)
            } catch {
                // The key no longer accepts the remembered token, e.g. after a PIN change elsewhere.
                guard token == nil, isPinAuthInvalid(error) else { throw error }
                try FidoTokenStore.delete(remembered)
                remembered = nil
            }
        }
        var fingerprints: [[String: Any]]?
        if let token, info.options.bioEnroll != nil {
            fingerprints = try await session.bioEnrollment(token: token).enrollments.enumerate().map {
                [
                    "template_id": hex($0.templateId),
                    // Empty names are shown as unnamed, like on desktop.
                    "name": $0.friendlyName.flatMap { $0.isEmpty ? nil : $0 as Any } ?? NSNull(),
                ]
            }
        }
        let retries = info.options.clientPin == true ? try await session.getPinRetries().retries : nil

        let data = try JSONSerialization.data(withJSONObject: [
            "state": [
                "info": [
                    "options": [
                        "clientPin": info.options.clientPin.map { $0 as Any } ?? NSNull(),
                        "credMgmt": info.options.credentialManagement ?? false,
                        "credentialMgmtPreview": info.options.credentialMgmtPreview ?? false,
                        "bioEnroll": info.options.bioEnroll.map { $0 as Any } ?? NSNull(),
                        "alwaysUv": info.options.alwaysUV ?? false,
                        "ep": info.options.enterpriseAttestation.map { $0 as Any } ?? NSNull(),
                        "perCredMgmtRO": info.options.perCredMgmtRO ?? false,
                    ],
                    "min_pin_length": Int(info.minPinLength ?? 4),
                    "force_pin_change": info.forcePinChange ?? false,
                    "remaining_disc_creds": info.remainingDiscoverableCredentials.map { Int($0) as Any } ?? NSNull(),
                ],
                "unlocked": token != nil,
                "unlocked_read": token != nil || remembered != nil,
                "pin_retries": retries.map { $0 as Any } ?? NSNull(),
            ],
            "credentials": credentials.map { $0 as Any } ?? NSNull(),
            "fingerprints": fingerprints.map { $0 as Any } ?? NSNull(),
            "result": result,
        ])
        guard let json = String(data: data, encoding: .utf8) else {
            throw FidoError.message("Failed to encode FIDO response")
        }
        return json
    }

    private static func supportsCredentialManagement(_ info: CTAP2.GetInfo.Response) -> Bool {
        info.options.credentialManagement == true || info.options.credentialMgmtPreview == true
    }

    private static func makeToken(
        _ session: CTAP2.Session,
        info: CTAP2.GetInfo.Response,
        pin: String
    ) async throws -> CTAP2.Token {
        var permissions = CTAP2.ClientPin.Permission()
        if supportsCredentialManagement(info) { permissions.insert(.credentialManagement) }
        if info.options.authenticatorConfig == true { permissions.insert(.authenticatorConfig) }
        if info.options.bioEnroll != nil { permissions.insert(.bioEnrollment) }
        guard permissions.isEmpty else {
            return try await session.getPinUVToken(using: .pin(pin), permissions: permissions)
        }
        // A token needs a permission; without other uses this only verifies the PIN.
        return try await session.getPinUVToken(
            using: .pin(pin),
            permissions: .getAssertion,
            rpId: "yubico-authenticator.example.com"
        )
    }

    /// Result for a rejected PIN, or rethrows `error` if it is not about the PIN.
    private static func pinFailure(_ error: Error, session: CTAP2.Session) async throws -> [String: Any] {
        guard let sessionError = error as? CTAP2.SessionError,
              case let .ctapError(code, _) = sessionError else { throw error }
        switch code {
        case .pinInvalid, .pinAuthInvalid, .pinBlocked, .pinAuthBlocked:
            let retries = (try? await session.getPinRetries().retries) ?? 0
            return [
                "success": false,
                "pinRetries": retries,
                "authBlocked": code == .pinAuthBlocked,
            ]
        case .pinPolicyViolation:
            return ["success": false, "pinViolation": true]
        default:
            throw error
        }
    }

    private static func isPinAuthInvalid(_ error: Error) -> Bool {
        guard let sessionError = error as? CTAP2.SessionError,
              case let .ctapError(code, _) = sessionError else { return false }
        return code == .pinAuthInvalid
    }

    private static func listCredentials(
        _ session: CTAP2.Session,
        token: CTAP2.Token
    ) async throws -> [[String: Any]] {
        let management = try await session.credentialManagement(token: token)
        var credentials: [[String: Any]] = []
        for rp in try await management.rps.enumerate() {
            for try await credential in management.credentials(for: rp.rpIdHash) {
                credentials.append([
                    "rp_id": rp.rp.id,
                    "credential_id": hex(credential.credentialId.id),
                    "user_id": hex(credential.user.id),
                    "user_name": credential.user.name ?? "",
                    "display_name": credential.user.displayName.map { $0 as Any } ?? NSNull(),
                ])
            }
        }
        return credentials
    }

    /// Streams capture events to Dart until the fingerprint is enrolled, timed out or cancelled.
    private static func registerFingerprint(
        _ bio: CTAP2.BioEnrollment,
        name: String?,
        enrollment: FidoEnrollment
    ) async throws -> [String: Any] {
        let capture = Task { () async throws -> Data? in
            for try await sample in bio.enroll() {
                switch sample {
                case .waitingForUser:
                    break
                case let .sample(status, remaining):
                    await enrollment.emit(status == .good
                        ? ["status": "capture", "remaining": Int(remaining)]
                        : ["status": "capture-error", "code": sampleCode(status)])
                case let .completed(templateId, _):
                    await enrollment.emit(["status": "capture", "remaining": 0])
                    return templateId
                }
            }
            return nil
        }
        enrollment.start(capture)
        let templateId: Data?
        do {
            templateId = try await capture.value
        } catch CTAP2.SessionError.ctapError(.userActionTimeout, _) {
            try? await bio.cancelEnrollment()
            return ["success": false, "status": "user-action-timeout"]
        } catch CTAP2.SessionError.ctapError(.keepaliveCancel, _) {
            templateId = nil
        }
        guard let templateId else {
            // Waits for the cancelled capture to finish, so the next operation finds the key idle.
            try? await bio.cancelEnrollment()
            return ["success": false, "status": "user-cancelled"]
        }
        if let name, !name.isEmpty {
            try await bio.setFriendlyName(name, for: templateId)
        }
        return ["success": true, "template_id": hex(templateId), "name": name.map { $0 as Any } ?? NSNull()]
    }

    /// The CTAP lastEnrollSampleStatus byte.
    private static func sampleCode(_ status: CTAP2.BioEnrollment.SampleStatus) -> Int {
        switch status {
        case .good: 0x00
        case .tooHigh: 0x01
        case .tooLow: 0x02
        case .tooLeft: 0x03
        case .tooRight: 0x04
        case .tooFast: 0x05
        case .tooSlow: 0x06
        case .poorQuality: 0x07
        case .tooSkewed: 0x08
        case .tooShort: 0x09
        case .mergeFailure: 0x0A
        case .exists: 0x0B
        case .noUserActivity: 0x0D
        case .noUserPresenceTransition: 0x0E
        case let .other(code): Int(code)
        }
    }

    private static func templateId(_ args: [String: Any]) throws -> Data {
        guard let templateId = parseHex(args["templateId"]) else { throw FidoError.message("Invalid fingerprint ID") }
        return templateId
    }

    private static func string(_ key: String, _ args: [String: Any]) throws -> String {
        guard let value = args[key] as? String else { throw FidoError.message("Missing FIDO argument: \(key)") }
        return value
    }

    private static func parseHex(_ raw: Any?) -> Data? {
        guard let value = raw as? String, !value.isEmpty, value.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Persistent read-only tokens ("remember PIN"), stored per key identifier like on Android and desktop.
private enum FidoTokenStore {
    struct Remembered {
        let identifier: String
        let token: CTAP2.Token
    }

    private static let service = "com.yubico.authenticator.fido.ppuat"

    /// Finds the stored token that decrypts this key's identifier.
    static func find(_ session: CTAP2.Session) async throws -> Remembered? {
        let stored = try readAll()
        guard !stored.isEmpty else { return nil }
        let info = try await session.getInfo()
        guard info.options.perCredMgmtRO == true, let encrypted = info.encIdentifier else { return nil }
        for (identifier, data) in stored {
            guard let first = data.first,
                  let version = CTAP2.ClientPin.ProtocolVersion(rawValue: Int(first)),
                  let token = try? CTAP2.Token(data: Data(data.dropFirst()), protocolVersion: version),
                  let decrypted = try? encrypted.decryptedData(using: token),
                  hex(decrypted) == identifier else { continue }
            return Remembered(identifier: identifier, token: token)
        }
        return nil
    }

    /// Gets a persistent token with `pin` and stores it. PIN errors are thrown.
    static func create(
        _ session: CTAP2.Session,
        info: CTAP2.GetInfo.Response,
        pin: String
    ) async throws -> Remembered? {
        guard let encrypted = info.encIdentifier else { return nil }
        let token = try await session.getPinUVToken(
            using: .pin(pin),
            permissions: .persistentCredentialManagement
        )
        let identifier = hex(try encrypted.decryptedData(using: token))
        try save(Data([UInt8(token.protocolVersion.rawValue)]) + token.data, identifier: identifier)
        return Remembered(identifier: identifier, token: token)
    }

    static func delete(_ remembered: Remembered?) throws {
        guard let remembered else { return }
        let status = SecItemDelete(query(remembered.identifier) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw FidoError.message("Could not delete the remembered FIDO PIN from Keychain (\(status))")
        }
    }

    private static func query(_ identifier: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let identifier { query[kSecAttrAccount as String] = identifier }
        return query
    }

    private static func readAll() throws -> [(String, Data)] {
        var request = query()
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw FidoError.message("Could not read the remembered FIDO PIN from Keychain (\(status))")
        }
        return items.compactMap { item in
            guard let identifier = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data else { return nil }
            return (identifier, data)
        }
    }

    private static func save(_ data: Data, identifier: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(identifier) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(identifier).merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw FidoError.message("Could not save the remembered FIDO PIN in Keychain (\(status))")
        }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Lets `cancelRegisterFingerprint` stop a running `registerFingerprint`.
private final class FidoEnrollment: @unchecked Sendable {
    private let send: @Sendable (String) async -> Void
    private let lock = NSLock()
    private var capture: Task<Data?, Error>?
    private var cancelled = false

    init(send: @escaping @Sendable (String) async -> Void) {
        self.send = send
    }

    func emit(_ event: [String: Any]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8) else { return }
        await send(json)
    }

    func start(_ capture: Task<Data?, Error>) {
        lock.lock()
        self.capture = capture
        let cancelled = cancelled
        lock.unlock()
        if cancelled { capture.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let capture = capture
        lock.unlock()
        capture?.cancel()
    }
}

private enum FidoError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .message(message): message
        }
    }
}
