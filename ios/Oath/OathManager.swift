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
import Security
import YubiKit

private let oathLog = Logger(subsystem: "com.yubico.authenticator", category: "oath")

/// MethodChannel handler for the OATH application.
///
/// Operations run through `ManagementManager`, which keeps them bound to the
/// selected YubiKey and transport and serializes them with other operations.
@MainActor
final class OathManager {
    static let channelName = "com.yubico.authenticator/oath"
    private static let methods: Set<String> = [
        "get", "unlock", "setPassword", "unsetPassword", "forgetPassword",
        "reset", "calculate", "addAccount", "addAccounts", "renameAccount", "deleteAccount",
    ]
    private let managementManager: ManagementManager
    private let controller = OathController()
    private var channel: FlutterMethodChannel?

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
        guard Self.methods.contains(call.method) else {
            return result(FlutterMethodNotImplemented)
        }
        let method = call.method
        let args = call.arguments as? [String: Any] ?? [:]
        let controller = controller
        if method == "forgetPassword" {
            guard let deviceId = args["deviceId"] as? String else {
                return result(FlutterError(code: "oath_error", message: "Missing OATH device ID", details: nil))
            }
            Task {
                do {
                    try await controller.forget(deviceId)
                    result(nil)
                } catch {
                    oathLog.error("forgetPassword failed: \(String(describing: error), privacy: .private)")
                    result(Self.flutterError(error))
                }
            }
            return
        }
        Task {
            do {
                let outcome = try await managementManager.runApplicationOperation(
                    expectedDevice: args["expectedDevice"],
                    capability: .oath,
                    acceptOtherNfcDevice: method == "get"
                ) { connection, scpKeyParams in
                    let json = try await controller.execute(
                        method,
                        args: args,
                        connection: connection,
                        scpKeyParams: scpKeyParams
                    )
                    guard method == "setPassword" else { return OathResponse(json: json, device: nil) }
                    // A first password makes OATH FIPS approved on FIPS keys,
                    // which the app reads from the device info.
                    do {
                        return OathResponse(
                            json: json,
                            device: try await ManagementManager.readNamedDevice(from: connection)
                        )
                    } catch {
                        oathLog.warning("Reading device info after setting the password failed: \(String(describing: error), privacy: .private)")
                        return OathResponse(json: json, device: nil)
                    }
                }
                if let device = outcome.otherDevice {
                    // Show the tapped key with the accounts read in the same tap.
                    managementManager.publishNfcDevice(
                        device,
                        extras: outcome.value.map { ["oath": $0.json] } ?? [:]
                    )
                    return result(FlutterError(
                        code: "device_switched",
                        message: "A different YubiKey was scanned.",
                        details: nil
                    ))
                }
                if let device = outcome.value?.device {
                    managementManager.publishDeviceUpdate(device, expectedDevice: args["expectedDevice"])
                }
                result(outcome.value?.json)
            } catch {
                let flutterError = Self.flutterError(error)
                if flutterError.code != "cancelled" {
                    oathLog.error("\(method, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                }
                result(flutterError)
            }
        }
    }

    private static func flutterError(_ error: Error) -> FlutterError {
        if let oathError = error as? OATHSessionError,
           case let .connectionError(connectionError, _) = oathError {
            return flutterError(connectionError)
        }
        if let code = ManagementManager.sharedErrorCode(for: error) {
            return FlutterError(code: code, message: String(describing: error), details: nil)
        }
        return FlutterError(code: "oath_error", message: error.localizedDescription, details: nil)
    }
}

private struct OathResponse: Sendable {
    let json: String
    /// Fresh device info, when the operation may have changed it.
    let device: NamedDevice?
}

private actor OathController {
    /// Operations that change the key. Their result is kept even if reading
    /// the accounts afterwards fails.
    private static let writes: Set<String> = [
        "setPassword", "unsetPassword", "reset", "addAccount", "addAccounts", "renameAccount",
        "deleteAccount",
    ]
    private var accessKeys: [String: Data] = [:]

    func forget(_ deviceId: String) throws {
        try OathKeychain.delete(deviceId)
        accessKeys.removeValue(forKey: deviceId)
    }

    func execute(
        _ method: String,
        args: [String: Any],
        connection: any SmartCardConnection,
        scpKeyParams: SCPKeyParams?
    ) async throws -> String {
        var session = try await OATHSession.makeSession(connection: connection, scpKeyParams: scpKeyParams)
        var metadata = await OathMetadata.read(session)
        if let expectedId = args["deviceId"] as? String, expectedId != metadata.deviceId {
            throw OathError.message("The scanned YubiKey does not match the selected OATH device")
        }
        var locked = metadata.hasKey
        var storedKey = try OathKeychain.read(metadata.deviceId)
        if method != "unlock" && method != "setPassword" && method != "unsetPassword" && method != "reset",
           locked, let key = accessKeys[metadata.deviceId] ?? storedKey {
            do {
                try await session.unlock(accessKey: key)
                accessKeys[metadata.deviceId] = key
                locked = false
            } catch OATHSessionError.invalidPassword {
                accessKeys.removeValue(forKey: metadata.deviceId)
                try OathKeychain.delete(metadata.deviceId)
                storedKey = nil
            }
        }

        var result: Any = NSNull()
        switch method {
        case "get":
            break
        case "unlock":
            let password = try string("password", args)
            do {
                let key = try await session.deriveAccessKey(from: password)
                if metadata.hasKey { try await session.unlock(accessKey: key) }
                accessKeys[metadata.deviceId] = metadata.hasKey ? key : nil
                locked = false
                if args["remember"] as? Bool == true && metadata.hasKey {
                    try OathKeychain.save(key, deviceId: metadata.deviceId)
                    storedKey = key
                }
                result = true
            } catch OATHSessionError.invalidPassword {
                result = false
            }
        case "setPassword", "unsetPassword":
            if metadata.hasKey {
                guard let current = args["current"] as? String else {
                    throw OathError.message("The current OATH password is required")
                }
                do {
                    try await session.unlock(password: current)
                    locked = false
                } catch OATHSessionError.invalidPassword {
                    return try await snapshot(
                        session, metadata: metadata, locked: true,
                        remembered: storedKey != nil, result: false, credentials: []
                    )
                }
            }
            if method == "setPassword" {
                let password = try string("password", args)
                guard !password.isEmpty else { throw OathError.message("OATH password must not be empty") }
                let key = try await session.deriveAccessKey(from: password)
                try await session.setAccessKey(key)
                accessKeys[metadata.deviceId] = key
                if storedKey != nil { try OathKeychain.save(key, deviceId: metadata.deviceId) }
                metadata.hasKey = true
            } else {
                try await session.deleteAccessKey()
                try OathKeychain.delete(metadata.deviceId)
                accessKeys.removeValue(forKey: metadata.deviceId)
                storedKey = nil
                metadata.hasKey = false
            }
            locked = false
            result = true
        case "reset":
            try await session.reset()
            try OathKeychain.delete(metadata.deviceId)
            accessKeys.removeValue(forKey: metadata.deviceId)
            storedKey = nil
            session = try await OATHSession.makeSession(connection: connection, scpKeyParams: scpKeyParams)
            metadata = await OathMetadata.read(session)
            locked = metadata.hasKey
        case "addAccount":
            try requireUnlocked(locked)
            let template = try makeTemplate(args)
            let credentials = try await session.listCredentials()
            guard !credentials.contains(where: { $0.id == Data(template.identifier.utf8) }) else {
                throw OathError.message("An OATH account with this name and issuer already exists")
            }
            let credential = try await session.addCredential(template: template)
            result = serialize(credential)
        case "addAccounts":
            // Adds all accounts in one session, so NFC needs a single tap.
            try requireUnlocked(locked)
            guard let accounts = args["accounts"] as? [[String: Any]], !accounts.isEmpty else {
                throw OathError.message("No OATH accounts to add")
            }
            let templates = try accounts.map { try makeTemplate($0) }
            var existing = Set(try await session.listCredentials().map(\.id))
            var added: [[String: Any]] = []
            var failure: String?
            for template in templates {
                do {
                    let id = Data(template.identifier.utf8)
                    guard !existing.contains(id) else {
                        throw OathError.message("An OATH account with this name and issuer already exists")
                    }
                    let credential = try await session.addCredential(template: template)
                    added.append(serialize(credential))
                    existing.insert(id)
                } catch {
                    // Report the accounts already added, so the app can show them.
                    guard !added.isEmpty else { throw error }
                    oathLog.warning("Adding OATH accounts stopped after \(added.count): \(String(describing: error), privacy: .private)")
                    failure = error.localizedDescription
                    break
                }
            }
            result = ["added": added, "error": failure.map { $0 as Any } ?? NSNull()]
        case "calculate", "renameAccount", "deleteAccount":
            try requireUnlocked(locked)
            let id = try string("credentialId", args)
            let credentials = try await session.listCredentials()
            guard let credential = credentials.first(where: { hex($0.id) == id }) else {
                throw OathError.message("The OATH account no longer exists on this YubiKey")
            }
            if method == "calculate" {
                // Only the requested code is returned, the app keeps the others.
                return try await snapshot(
                    session, metadata: metadata, locked: locked, remembered: storedKey != nil,
                    result: try await calculate(session, credential: credential), credentials: nil
                )
            } else if method == "renameAccount" {
                let name = try string("name", args)
                guard !name.isEmpty else { throw OathError.message("OATH account name must not be empty") }
                let issuer = args["issuer"] as? String
                let identifier = credentialIdentifier(name: name, issuer: issuer, type: credential.type)
                try validateIdentifier(identifier)
                guard !credentials.contains(where: { $0.id != credential.id && $0.id == Data(identifier.utf8) }) else {
                    throw OathError.message("An OATH account with this name and issuer already exists")
                }
                try await session.renameCredential(credential, newName: name, newIssuer: issuer)
                var renamed = serialize(credential)
                renamed["id"] = hex(Data(identifier.utf8))
                renamed["name"] = name
                renamed["issuer"] = issuer.map { $0 as Any } ?? NSNull()
                result = renamed
            } else {
                try await session.deleteCredential(credential)
            }
        default:
            throw OathError.message("Unknown OATH operation")
        }
        var pairs: [[String: Any]]?
        do {
            pairs = try await readPairs(session, locked: locked)
        } catch where Self.writes.contains(method) {
            // The key has applied the change, so report it and let the app
            // update the accounts it already has.
            oathLog.warning("\(method, privacy: .public) succeeded but reading accounts failed: \(String(describing: error), privacy: .private)")
        }
        return try await snapshot(
            session, metadata: metadata, locked: locked, remembered: storedKey != nil,
            result: result, credentials: pairs
        )
    }

    private func readPairs(_ session: OATHSession, locked: Bool) async throws -> [[String: Any]] {
        guard !locked else { return [] }
        var pairs: [[String: Any]] = []
        for (credential, code) in try await session.calculateCredentialCodes() {
            var serializedCode = code.map(serialize)
            if code != nil && credential.issuer == "Steam" && credential.type.period != nil {
                serializedCode = try await calculate(session, credential: credential)
            }
            pairs.append([
                "credential": serialize(credential),
                "code": serializedCode.map { $0 as Any } ?? NSNull(),
            ])
        }
        return pairs
    }

    /// `credentials` is nil when the accounts were not read again.
    private func snapshot(
        _ session: OATHSession,
        metadata: OathMetadata,
        locked: Bool,
        remembered: Bool,
        result: Any,
        credentials: [[String: Any]]?
    ) async throws -> String {
        let version = await session.version
        let data = try JSONSerialization.data(withJSONObject: [
            "state": [
                "device_id": metadata.deviceId,
                "version": [version.major, version.minor, version.micro],
                "has_key": metadata.hasKey,
                "locked": locked,
                "remembered": remembered,
                "keystore": "allowed",
            ],
            "credentials": credentials.map { $0 as Any } ?? NSNull(),
            "result": result,
        ])
        guard let json = String(data: data, encoding: .utf8) else {
            throw OathError.message("Failed to encode OATH response")
        }
        return json
    }

    private func calculate(_ session: OATHSession, credential: OATHSession.Credential) async throws -> [String: Any] {
        let now = Date()
        if credential.issuer == "Steam", let period = credential.type.period {
            var counter = UInt64(now.timeIntervalSince1970 / period).bigEndian
            let challenge = withUnsafeBytes(of: &counter) { Data($0) }
            let response = try await session.calculateCredentialResponse(for: credential.id, challenge: challenge)
            guard let last = response.last else { throw OathError.message("Empty Steam response") }
            let offset = Int(last & 0x0f)
            guard response.count >= offset + 4 else { throw OathError.message("Invalid Steam response") }
            var number = response.dropFirst(offset).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & 0x7fffffff
            let alphabet = Array("23456789BCDFGHJKMNPQRTVWXY")
            var value = ""
            for _ in 0..<5 {
                value.append(alphabet[Int(number % UInt32(alphabet.count))])
                number /= UInt32(alphabet.count)
            }
            let start = Int(now.timeIntervalSince1970 / period) * Int(period)
            return ["value": value, "valid_from": start, "valid_to": start + Int(period)]
        }
        return serialize(try await session.calculateCredentialCode(for: credential, timestamp: now))
    }

    private func serialize(_ credential: OATHSession.Credential) -> [String: Any] {
        [
            "device_id": credential.deviceId,
            "id": hex(credential.id),
            "issuer": credential.issuer.map { $0 as Any } ?? NSNull(),
            "name": credential.name,
            "oath_type": Int(credential.type.code),
            "period": Int(credential.type.period ?? 0),
            "touch_required": credential.requiresTouch,
        ]
    }

    private func serialize(_ code: OATHSession.Code) -> [String: Any] {
        [
            "value": code.code,
            "valid_from": Int(code.validFrom.timeIntervalSince1970),
            "valid_to": code.validTo.timeIntervalSince1970.isFinite ? Int(code.validTo.timeIntervalSince1970) : 0,
        ]
    }

    private func makeTemplate(_ args: [String: Any]) throws -> OATHSession.CredentialTemplate {
        guard let raw = args["credential"] as? [String: Any],
              let name = raw["name"] as? String, !name.isEmpty,
              let secret = raw["secret"] as? FlutterStandardTypedData, !secret.data.isEmpty,
              let algorithmValue = raw["hash_algorithm"] as? UInt8,
              let algorithm = OATHSession.HashAlgorithm(rawValue: algorithmValue),
              let digits = raw["digits"] as? UInt8, (6...8).contains(digits),
              let typeValue = raw["oath_type"] as? Int else {
            throw OathError.message("Invalid OATH credential")
        }
        let type: OATHSession.CredentialType
        if typeValue == 0x20, let period = raw["period"] as? Int, period > 0 {
            type = .totp(period: Double(period))
        } else if typeValue == 0x10, let counter = raw["counter"] as? UInt32 {
            type = .hotp(counter: counter)
        } else {
            throw OathError.message("Invalid OATH type, period or counter")
        }
        let issuer = raw["issuer"] as? String
        try validateIdentifier(credentialIdentifier(name: name, issuer: issuer, type: type))
        return OATHSession.CredentialTemplate(
            type: type, algorithm: algorithm, secret: secret.data, issuer: issuer, name: name,
            digits: digits, requiresTouch: args["requireTouch"] as? Bool ?? false
        )
    }

    private func credentialIdentifier(name: String, issuer: String?, type: OATHSession.CredentialType) -> String {
        let label = issuer.map { "\($0):\(name)" } ?? name
        if let period = type.period, period != 30 { return "\(Int(period))/\(label)" }
        return label
    }

    private func validateIdentifier(_ identifier: String) throws {
        guard !identifier.isEmpty, identifier.utf8.count <= 64 else {
            throw OathError.message("OATH account name and issuer must fit within 64 bytes")
        }
    }

    private func string(_ key: String, _ args: [String: Any]) throws -> String {
        guard let value = args[key] as? String else { throw OathError.message("Missing OATH argument: \(key)") }
        return value
    }

    private func requireUnlocked(_ locked: Bool) throws {
        if locked { throw OathError.message("Unlock OATH before managing accounts") }
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

private struct OathMetadata {
    let deviceId: String
    var hasKey: Bool

    static func read(_ session: OATHSession) async -> OathMetadata {
        OathMetadata(deviceId: await session.deviceId, hasKey: await session.hasAccessKey)
    }
}

private enum OathKeychain {
    private static let service = "com.yubico.authenticator.oath.access-key"

    private static func query(_ deviceId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: deviceId,
        ]
    }

    static func read(_ deviceId: String) throws -> Data? {
        var request = query(deviceId)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw OathError.message("Could not read the OATH access key from Keychain (\(status))")
        }
        return data
    }

    static func save(_ data: Data, deviceId: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(deviceId) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(deviceId).merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw OathError.message("Could not save the OATH access key in Keychain (\(status))")
        }
    }

    static func delete(_ deviceId: String) throws {
        let status = SecItemDelete(query(deviceId) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OathError.message("Could not delete the OATH access key from Keychain (\(status))")
        }
    }
}

private enum OathError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .message(message): message
        }
    }
}
