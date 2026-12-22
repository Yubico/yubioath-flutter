/*
 * Copyright (C) 2026 Yubico.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *       http://www.apache.org/licenses/LICENSE-2.0
 */

import CommonCrypto
import CryptoTokenKit
import Flutter
import Foundation
import OSLog
import YubiKit

private let pivLog = Logger(subsystem: "com.yubico.authenticator", category: "piv")

/// MethodChannel handler for the PIV application.
///
/// Every device call runs in one connection (one NFC tap) and returns the PIV
/// state, plus the slots when they may have changed. Dart keeps the PIN and
/// management key in memory and sends them with each call.
@MainActor
final class PivManager {
    static let channelName = "com.yubico.authenticator/piv"
    private static let deviceMethods: Set<String> = [
        "get", "reset", "authenticate", "verifyPin", "changePin", "changePuk", "unblockPin",
        "setManagementKey", "generate", "importFile", "delete", "moveKey",
    ]
    /// Operations that can change the FIPS status in the device info.
    private static let deviceInfoMethods: Set<String> = ["reset", "changePin", "changePuk", "setManagementKey"]
    private let managementManager: ManagementManager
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
        let method = call.method
        let args = call.arguments as? [String: Any] ?? [:]
        if method == "examineFile" || method == "validateRfc4514" {
            // Files are read without a YubiKey.
            Task {
                let outcome = await Task.detached { Result { try PivController.local(method, args: args) } }.value
                switch outcome {
                case .success(let json):
                    result(json)
                case .failure(let error):
                    pivLog.error("\(method, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                    result(Self.flutterError(error))
                }
            }
            return
        }
        guard Self.deviceMethods.contains(method) else {
            return result(FlutterMethodNotImplemented)
        }
        let readsDeviceInfo = Self.deviceInfoMethods.contains(method)
        Task {
            do {
                let outcome = try await managementManager.runApplicationOperation(
                    expectedDevice: args["expectedDevice"],
                    capability: .piv
                ) { connection, scpKeyParams in
                    let json = try await PivController.execute(
                        method,
                        args: args,
                        connection: connection,
                        scpKeyParams: scpKeyParams
                    )
                    guard readsDeviceInfo else { return PivResponse(json: json, device: nil) }
                    do {
                        return PivResponse(
                            json: json,
                            device: try await ManagementManager.readNamedDevice(from: connection)
                        )
                    } catch {
                        pivLog.warning("Reading device info after \(method, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                        return PivResponse(json: json, device: nil)
                    }
                }
                if let device = outcome.value?.device {
                    managementManager.publishDeviceUpdate(device, expectedDevice: args["expectedDevice"])
                }
                result(outcome.value?.json)
            } catch {
                let flutterError = Self.flutterError(error)
                if flutterError.code != "cancelled" {
                    pivLog.error("\(method, privacy: .public) failed: \(String(describing: error), privacy: .private)")
                }
                result(flutterError)
            }
        }
    }

    private static func flutterError(_ error: Error) -> FlutterError {
        if case let .connectionError(connectionError, _)? = error as? PIVSessionError {
            return flutterError(connectionError)
        }
        if let code = ManagementManager.sharedErrorCode(for: error) {
            return FlutterError(code: code, message: String(describing: error), details: nil)
        }
        if error is PivAuthenticationError {
            // Dart forgets the PIN and management key it sent.
            return FlutterError(code: "piv_auth_failed", message: error.localizedDescription, details: nil)
        }
        return FlutterError(code: "piv_error", message: error.localizedDescription, details: nil)
    }
}

private struct PivResponse: Sendable {
    let json: String
    /// Fresh device info, when the operation may have changed it.
    let device: NamedDevice?
}

/// The PIN or management key sent from Dart was missing or rejected.
private struct PivAuthenticationError: LocalizedError {
    var errorDescription: String? { "PIV authentication failed" }
}

private enum PivController {
    private static let defaultKey = Data([1, 2, 3, 4, 5, 6, 7, 8, 1, 2, 3, 4, 5, 6, 7, 8, 1, 2, 3, 4, 5, 6, 7, 8])
    private static let slots: [PIV.Slot] = [.authentication, .signature, .keyManagement, .cardAuth] +
        (0x82...0x95).compactMap { PIV.Slot(rawValue: UInt8($0)) }

    static func execute(
        _ method: String,
        args: [String: Any],
        connection: any SmartCardConnection,
        scpKeyParams: SCPKeyParams?
    ) async throws -> String {
        var session = try await PIVSession.makeSession(connection: connection, scpKeyParams: scpKeyParams)
        var pivman = try await Pivman.read(session)
        var authenticated = false
        // PIN and key changes leave the slots as they are.
        var readSlots = true
        var result: Any = NSNull()

        switch method {
        case "get":
            break
        case "reset":
            try await session.reset()
            session = try await PIVSession.makeSession(connection: connection, scpKeyParams: scpKeyParams)
            pivman = try await Pivman.read(session)
        case "authenticate":
            readSlots = false
            authenticated = try await authenticate(session, key: PivCrypto.unhex(string("key", args)))
            result = ["status": authenticated]
        case "verifyPin":
            readSlots = false
            let pin = try string("pin", args)
            switch try await session.verifyPin(pin) {
            case .success:
                if pivman.isProtected {
                    authenticated = try await authenticateProtected(session, pin: pin, pivman: pivman)
                }
                result = ["status": "success"]
            case .fail(let retries):
                result = invalidPin(retries)
            case .pinLocked:
                result = invalidPin(0)
            }
        case "changePin", "changePuk", "unblockPin":
            readSlots = false
            result = try await changeReference(method, session: session, args: args, pivman: &pivman)
        case "setManagementKey":
            readSlots = false
            try await authorize(session, args: args, pivman: pivman)
            authenticated = true
            try await setManagementKey(session, args: args, pivman: &pivman)
        case "generate":
            result = try await generate(session, args: args, pivman: pivman)
            authenticated = true
        case "importFile":
            result = try await importFile(session, args: args, pivman: pivman)
            authenticated = true
        case "delete":
            let slot = try slot(args)
            let deleteCert = args["deleteCert"] as? Bool ?? false
            let deleteKey = args["deleteKey"] as? Bool ?? false
            guard deleteCert || deleteKey else { throw PivError.message("Missing delete option") }
            try await authorize(session, args: args, pivman: pivman)
            authenticated = true
            if deleteCert {
                try await session.deleteCertificate(in: slot)
                try await putChuid(session)
            }
            if deleteKey {
                try await session.deleteKey(in: slot)
            }
        case "moveKey":
            let source = try slot(args)
            let destination = try slot(args, name: "destination")
            try await authorize(session, args: args, pivman: pivman)
            authenticated = true
            let certificate = args["includeCertificate"] as? Bool == true
                ? try await session.getObject(objectId: objectId(source)) : nil
            if args["overwriteKey"] as? Bool == true {
                try await session.deleteKey(in: destination)
            }
            try await session.moveKey(from: source, to: destination)
            if let certificate {
                try await session.putObject(certificate, objectId: objectId(destination))
                try await session.deleteCertificate(in: source)
                try await putChuid(session)
            }
        default:
            throw PivError.message("Unknown PIV operation")
        }
        return try await snapshot(
            session, pivman: pivman, authenticated: authenticated, readSlots: readSlots, result: result
        )
    }

    /// Reads a file to import, without a YubiKey.
    static func local(_ method: String, args: [String: Any]) throws -> String {
        if method == "validateRfc4514" {
            let valid = (try? PivCrypto.distinguishedName(string("data", args))) != nil
            return try json(["status": valid])
        }
        let data = try PivCrypto.unhex(string("data", args))
        let password = args["password"] as? String
        let material: PivCrypto.Material
        do {
            material = try PivCrypto.parse(data, password: password)
        } catch PivError.invalidPassword {
            return try json(["status": false])
        } catch {
            // Like Android, an unsupported file has no key or certificate.
            pivLog.info("Could not read PIV file: \(String(describing: error), privacy: .private)")
            material = PivCrypto.Material()
        }
        let certificate = material.certificate()
        var response: [String: Any] = [
            "status": true,
            "password": password != nil,
            "key_type": material.key.flatMap { PivCrypto.keyType($0.publicKey) }?.rawValue as Any? ?? NSNull(),
            "cert_info": certificate.flatMap { try? PivCrypto.certInfo($0) } as Any? ?? NSNull(),
        ]
        // `publicKey` is the key in the target slot.
        if material.key == nil, let certificate,
           let slotKey = (args["publicKey"] as? String).flatMap({ PivCrypto.pemData($0, label: "PUBLIC KEY") }) {
            let certificateKey = (try? PivCrypto.publicKey(certificate)) ?? nil
            response["public_key_match"] = certificateKey?.spki == slotKey
        }
        return try json(response)
    }

    // MARK: - Operations

    private static func changeReference(
        _ method: String,
        session: PIVSession,
        args: [String: Any],
        pivman: inout Pivman
    ) async throws -> [String: Any] {
        let current = try string(method == "changePin" ? "pin" : "puk", args)
        let new = try string(method == "changePuk" ? "newPuk" : "newPin", args)
        do {
            switch method {
            case "changePin": try await session.changePin(from: current, to: new)
            case "changePuk": try await session.changePuk(from: current, to: new)
            default: try await session.unblockPin(with: current, newPin: new)
            }
        } catch PIVSessionError.invalidPin(let retries, _) {
            return invalidPin(retries)
        } catch let error where error.responseStatus?.status == .conditionsNotSatisfied {
            return ["status": "pin-complexity"]
        }
        if method == "changePin", pivman.salt != nil {
            // A PIN-derived management key follows the PIN, like in ykman.
            let oldKey = try deriveKey(current, salt: pivman.salt!)
            try await session.authenticate(with: oldKey)
            try await verify(session, pin: new)
            let salt = try PivCrypto.random(16)
            try await session.setManagementKey(deriveKey(new, salt: salt), type: .tripleDES, requiresTouch: false)
            pivman.salt = salt
            try await pivman.write(session)
        }
        return ["status": "success"]
    }

    /// Follows ykman's `pivman_set_mgm_key`.
    private static func setManagementKey(
        _ session: PIVSession,
        args: [String: Any],
        pivman: inout Pivman
    ) async throws {
        let key = try PivCrypto.unhex(string("key", args))
        guard let raw = args["keyType"] as? Int, let rawType = UInt8(exactly: raw),
              let type = PIV.ManagementKeyType(rawValue: rawType) else {
            throw PivError.message("Invalid management key type")
        }
        let store = args["storeKey"] as? Bool == true
        if store && !pivman.isProtected {
            // Reading the protected object requires the PIN.
            guard let pin = args["pin"] as? String else { throw PivAuthenticationError() }
            try await verify(session, pin: pin)
        }
        var protectedReadable = false
        var protectedKey: Data?
        if store || pivman.hasStoredKey {
            do {
                protectedKey = try await Pivman.protectedKey(session)
                protectedReadable = true
            } catch {
                if store { throw error }
            }
        }
        try await session.setManagementKey(key, type: type, requiresTouch: false)
        pivman.salt = nil
        pivman.setStoredKey(store)
        try await pivman.write(session)
        if store {
            try await Pivman.writeProtectedKey(session, key: key)
        } else if protectedReadable, protectedKey != nil {
            do {
                try await Pivman.writeProtectedKey(session, key: nil)
            } catch {
                pivLog.info("Could not clear the stored management key: \(String(describing: error), privacy: .private)")
            }
        }
    }

    private static func generate(
        _ session: PIVSession,
        args: [String: Any],
        pivman: Pivman
    ) async throws -> [String: Any] {
        let slot = try slot(args)
        let keyType = try keyType(args)
        let pinPolicy = try pinPolicy(args)
        let touchPolicy = try touchPolicy(args)
        let generateType = try string("generateType", args)
        var subject: Data?
        var validFrom: Date?
        var validTo: Date?
        switch generateType {
        case "publicKey":
            break
        case "csr":
            subject = try PivCrypto.distinguishedName(string("subject", args))
        case "certificate":
            subject = try PivCrypto.distinguishedName(string("subject", args))
            validFrom = try date("validFrom", args)
            validTo = try date("validTo", args)
        default:
            throw PivError.message("Invalid generate type: \(generateType)")
        }
        if subject != nil, case .x25519 = keyType {
            throw PivError.message("X25519 keys cannot sign")
        }
        if let validFrom, let validTo, validTo < validFrom {
            throw PivError.message("The certificate expires before it is valid")
        }

        try await authorize(session, args: args, pivman: pivman)
        let publicKey = try await session.generateKey(
            in: slot, type: keyType, pinPolicy: pinPolicy, touchPolicy: touchPolicy
        )
        let publicKeyPem = PivCrypto.pem("PUBLIC KEY", publicKey.spki)
        guard let subject else {
            return ["public_key": publicKeyPem, "result": publicKeyPem]
        }
        // Signing may require the PIN, verified right before use.
        if pinPolicy != .never, let pin = args["pin"] as? String {
            try await verify(session, pin: pin)
        }
        let document = try await PivCrypto.generateDocument(
            session: session, slot: slot, key: publicKey, subject: subject,
            validFrom: validFrom, validTo: validTo
        )
        if generateType == "csr" {
            return ["public_key": publicKeyPem, "result": PivCrypto.pem("CERTIFICATE REQUEST", document)]
        }
        try await session.putCertificate(X509Cert(der: document), in: slot)
        try await putChuid(session)
        return ["public_key": publicKeyPem, "result": PivCrypto.pem("CERTIFICATE", document)]
    }

    private static func importFile(
        _ session: PIVSession,
        args: [String: Any],
        pivman: Pivman
    ) async throws -> [String: Any] {
        let slot = try slot(args)
        let pinPolicy = try pinPolicy(args)
        let touchPolicy = try touchPolicy(args)
        let material = try PivCrypto.parse(
            PivCrypto.unhex(string("data", args)), password: args["password"] as? String
        )
        let certificate = material.certificate()
        guard material.key != nil || certificate != nil else {
            throw PivError.message("The file has no key or certificate")
        }

        try await authorize(session, args: args, pivman: pivman)
        switch material.key {
        case .rsa(let key):
            try await session.putPrivateKey(key, in: slot, pinPolicy: pinPolicy, touchPolicy: touchPolicy)
        case .ec(let key):
            try await session.putPrivateKey(key, in: slot, pinPolicy: pinPolicy, touchPolicy: touchPolicy)
        case .ed25519(let key):
            try await session.putPrivateKey(key, in: slot, pinPolicy: pinPolicy, touchPolicy: touchPolicy)
        case .x25519(let key):
            try await session.putPrivateKey(key, in: slot, pinPolicy: pinPolicy, touchPolicy: touchPolicy)
        case nil:
            break
        }
        if let certificate {
            try await session.putCertificate(certificate, in: slot)
            try await putChuid(session)
        }
        let metadata = try await slotMetadata(session, slot: slot)
        return [
            "metadata": metadata.map(serialize) as Any? ?? NSNull(),
            "public_key": metadata.map { PivCrypto.pem("PUBLIC KEY", $0.publicKey.spki) } as Any? ?? NSNull(),
            "certificate": certificate.map { PivCrypto.pem("CERTIFICATE", $0.der) } as Any? ?? NSNull(),
        ]
    }

    // MARK: - Authentication

    /// Authenticates with the management key for a change, using the PIN for
    /// a PIN-protected key.
    private static func authorize(_ session: PIVSession, args: [String: Any], pivman: Pivman) async throws {
        if pivman.isProtected {
            guard let pin = args["pin"] as? String else { throw PivAuthenticationError() }
            try await verify(session, pin: pin)
            guard try await authenticateProtected(session, pin: pin, pivman: pivman) else {
                throw PivAuthenticationError()
            }
        } else {
            let key = try (args["managementKey"] as? String).map(PivCrypto.unhex) ?? defaultKey
            guard try await authenticate(session, key: key) else { throw PivAuthenticationError() }
        }
    }

    /// Authenticates with the PIN-derived or stored management key, after the
    /// PIN has been verified. Returns whether the key was accepted.
    private static func authenticateProtected(_ session: PIVSession, pin: String, pivman: Pivman) async throws -> Bool {
        let key = if let salt = pivman.salt {
            try deriveKey(pin, salt: salt)
        } else {
            try await Pivman.protectedKey(session)
        }
        guard let key else { return false }
        let authenticated = try await authenticate(session, key: key)
        // Verify the PIN last, like ykman.
        try await verify(session, pin: pin)
        return authenticated
    }

    /// Returns false if the YubiKey rejects the management key.
    private static func authenticate(_ session: PIVSession, key: Data) async throws -> Bool {
        do {
            try await session.authenticate(with: key)
            return true
        } catch PIVSessionError.authenticationFailed, PIVSessionError.invalidKeyLength {
            return false
        } catch let error where error.responseStatus?.status == .securityConditionNotSatisfied {
            return false
        }
    }

    private static func verify(_ session: PIVSession, pin: String) async throws {
        guard case .success = try await session.verifyPin(pin) else { throw PivAuthenticationError() }
    }

    private static func deriveKey(_ pin: String, salt: Data) throws -> Data {
        try PivCrypto.deriveKey(
            password: pin, salt: salt, rounds: 10000, length: 24, prf: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
        )
    }

    private static func invalidPin(_ attemptsRemaining: Int) -> [String: Any] {
        ["status": "invalid-pin", "attemptsRemaining": attemptsRemaining]
    }

    // MARK: - State

    private static func snapshot(
        _ session: PIVSession,
        pivman: Pivman,
        authenticated: Bool,
        readSlots: Bool,
        result: Any
    ) async throws -> String {
        let version = await session.version
        let supportsBio: Bool
        do {
            _ = try await session.getBioMetadata()
            supportsBio = true
        } catch {
            if isConnectionError(error) { throw error }
            supportsBio = false
        }
        var metadata: Any = NSNull()
        let pinAttempts: Int
        if await session.supports(.metadata) {
            let managementKey = try await session.getManagementKeyMetadata()
            let pin = try await session.getPinMetadata()
            let puk = try await session.getPukMetadata()
            pinAttempts = pin.retriesRemaining
            metadata = [
                "management_key_metadata": [
                    "key_type": Int(managementKey.keyType.rawValue),
                    "default_value": managementKey.isDefault,
                    "touch_policy": Int(managementKey.touchPolicy.rawValue),
                ],
                "pin_metadata": serialize(pin),
                "puk_metadata": serialize(puk),
            ]
        } else {
            pinAttempts = try await session.getPinAttempts()
        }
        var slots: Any = NSNull()
        if readSlots {
            var list: [[String: Any]] = []
            for slot in Self.slots {
                list.append(try await readSlot(session, slot: slot))
            }
            slots = list
        }
        return try json([
            "state": [
                "version": [Int(version.major), Int(version.minor), Int(version.micro)],
                "authenticated": authenticated,
                "derived_key": pivman.hasDerivedKey,
                "stored_key": pivman.hasStoredKey,
                "pin_attempts": pinAttempts,
                "supports_bio": supportsBio,
                "chuid": try await readObject(session, id: PIV.ObjectId.chuid).map(PivCrypto.hex) as Any? ?? NSNull(),
                "ccc": try await readObject(session, id: PIV.ObjectId.ccc).map(PivCrypto.hex) as Any? ?? NSNull(),
                "metadata": metadata,
            ] as [String: Any],
            "slots": slots,
            "result": result,
        ])
    }

    /// Missing or unreadable keys and certificates show as empty, like on Android.
    private static func readSlot(_ session: PIVSession, slot: PIV.Slot) async throws -> [String: Any] {
        let metadata = try await slotMetadata(session, slot: slot)
        var certificate: X509Cert?
        do {
            certificate = try await session.getCertificate(in: slot)
        } catch {
            if isConnectionError(error) { throw error }
        }
        let certInfo = certificate.flatMap { try? PivCrypto.certInfo($0) }
        if certInfo == nil { certificate = nil }
        let certificateKey = certificate.flatMap { (try? PivCrypto.publicKey($0)) ?? nil }
        let publicKeyMatch: Bool? = if let metadata, let certificateKey {
            metadata.publicKey == certificateKey
        } else {
            nil
        }
        return [
            "slot": Int(slot.rawValue),
            "metadata": metadata.map(serialize) as Any? ?? NSNull(),
            "cert_info": certInfo as Any? ?? NSNull(),
            "public_key_match": publicKeyMatch as Any? ?? NSNull(),
            "certificate": certificate.map { PivCrypto.pem("CERTIFICATE", $0.der) } as Any? ?? NSNull(),
        ]
    }

    private static func slotMetadata(_ session: PIVSession, slot: PIV.Slot) async throws -> PIV.SlotMetadata? {
        guard await session.supports(.metadata) else { return nil }
        do {
            let metadata = try await session.getMetadata(in: slot)
            // The app does not show post-quantum keys.
            return PivCrypto.keyType(metadata.publicKey) == nil ? nil : metadata
        } catch {
            if isConnectionError(error) { throw error }
            return nil
        }
    }

    private static func serialize(_ metadata: PIV.SlotMetadata) -> [String: Any] {
        [
            "key_type": Int(metadata.keyType.rawValue),
            "pin_policy": Int(metadata.pinPolicy.rawValue),
            "touch_policy": Int(metadata.touchPolicy.rawValue),
            "generated": metadata.generated,
            "public_key": PivCrypto.pem("PUBLIC KEY", metadata.publicKey.spki),
        ]
    }

    private static func serialize(_ metadata: PIV.PinPukMetadata) -> [String: Any] {
        [
            "default_value": metadata.isDefault,
            "total_attempts": metadata.retriesTotal,
            "attempts_remaining": metadata.retriesRemaining,
        ]
    }

    private static func isConnectionError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .connectionError? = error as? PIVSessionError { return true }
        return false
    }

    // MARK: - Objects

    /// The object's data, or nil if it does not exist.
    static func readObject(_ session: PIVSession, id: Data) async throws -> Data? {
        do {
            return try await session.getObject(objectId: id)
        } catch let error where [.fileNotFound, .referencedDataNotFound].contains(error.responseStatus?.status) {
            return nil
        }
    }

    /// The certificate object of a slot (`PIV.Slot.objectId` is internal in YubiKit).
    private static func objectId(_ slot: PIV.Slot) throws -> Data {
        let id: UInt8
        switch slot {
        case .authentication: id = 0x05
        case .signature: id = 0x0a
        case .keyManagement: id = 0x0b
        case .cardAuth: id = 0x01
        default:
            guard (0x82...0x95).contains(slot.rawValue) else { throw PivError.message("Invalid PIV slot") }
            id = 0x0d + slot.rawValue - 0x82
        }
        return Data([0x5f, 0xc1, id])
    }

    /// A new CHUID, like ykman and Android write when certificates change.
    private static func putChuid(_ session: PIVSession) async throws {
        // Non-Federal Issuer FASC-N, expiring 2030-01-01.
        let fascN = try PivCrypto.unhex("d4e739da739ced39ce739d836858210842108421c84210c3eb")
        let chuid = PivCrypto.tlv(0x30, fascN) + PivCrypto.tlv(0x34, try PivCrypto.random(16)) +
            PivCrypto.tlv(0x35, Data("20300101".utf8)) + PivCrypto.tlv(0x3e, Data()) + PivCrypto.tlv(0xfe, Data())
        try await session.putObject(chuid, objectId: PIV.ObjectId.chuid)
    }

    // MARK: - Arguments

    private static func string(_ name: String, _ args: [String: Any]) throws -> String {
        guard let value = args[name] as? String else { throw PivError.message("Missing PIV argument: \(name)") }
        return value
    }

    private static func byte(_ name: String, _ args: [String: Any]) throws -> UInt8 {
        guard let value = args[name] as? Int, let byte = UInt8(exactly: value) else {
            throw PivError.message("Invalid PIV argument: \(name)")
        }
        return byte
    }

    private static func slot(_ args: [String: Any], name: String = "slot") throws -> PIV.Slot {
        guard let raw = UInt8(try string(name, args), radix: 16), let slot = PIV.Slot(rawValue: raw) else {
            throw PivError.message("Invalid PIV slot")
        }
        return slot
    }

    private static func keyType(_ args: [String: Any]) throws -> PIV.KeyType {
        guard let type = PIV.KeyType(rawValue: try byte("keyType", args)) else {
            throw PivError.message("Invalid PIV key type")
        }
        return type
    }

    private static func pinPolicy(_ args: [String: Any]) throws -> PIV.PinPolicy {
        guard let policy = PIV.PinPolicy(rawValue: try byte("pinPolicy", args)) else {
            throw PivError.message("Invalid PIN policy")
        }
        return policy
    }

    private static func touchPolicy(_ args: [String: Any]) throws -> PIV.TouchPolicy {
        guard let policy = PIV.TouchPolicy(rawValue: try byte("touchPolicy", args)) else {
            throw PivError.message("Invalid touch policy")
        }
        return policy
    }

    /// A `yyyy-MM-dd` date at midnight UTC, like Android and the desktop helper.
    private static func date(_ name: String, _ args: [String: Any]) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: try string(name, args)) else {
            throw PivError.message("Invalid date: \(name)")
        }
        return date
    }

    private static func json(_ data: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self)
    }
}

/// Yubico's PIV management data (ykman `PivmanData`), which records a
/// PIN-derived (salt) or PIN-protected (stored) management key.
private struct Pivman {
    private static let storedKeyFlag: UInt8 = 0x02

    private var flags: UInt8?
    var salt: Data?
    private var pinTimestamp: Data?

    var hasDerivedKey: Bool { salt != nil }
    var hasStoredKey: Bool { (flags ?? 0) & Self.storedKeyFlag != 0 }
    var isProtected: Bool { hasDerivedKey || hasStoredKey }

    mutating func setStoredKey(_ stored: Bool) {
        if stored {
            flags = (flags ?? 0) | Self.storedKeyFlag
        } else if let flags {
            self.flags = flags & ~Self.storedKeyFlag
        }
    }

    static func read(_ session: PIVSession) async throws -> Pivman {
        guard let data = try await PivController.readObject(session, id: PIV.ObjectId.pivman), !data.isEmpty else {
            return Pivman()
        }
        let fields = try PivCrypto.children(data, tag: 0x80)
        var pivman = Pivman()
        pivman.flags = fields.first { $0.tag == 0x81 }?.value.first
        pivman.salt = fields.first { $0.tag == 0x82 }?.value
        pivman.pinTimestamp = fields.first { $0.tag == 0x83 }?.value
        return pivman
    }

    func write(_ session: PIVSession) async throws {
        var data = Data()
        if let flags { data += PivCrypto.tlv(0x81, Data([flags])) }
        if let salt { data += PivCrypto.tlv(0x82, salt) }
        if let pinTimestamp { data += PivCrypto.tlv(0x83, pinTimestamp) }
        try await session.putObject(PivCrypto.tlv(0x80, data), objectId: PIV.ObjectId.pivman)
    }

    /// The stored management key. Reading it requires the PIN.
    static func protectedKey(_ session: PIVSession) async throws -> Data? {
        guard let data = try await PivController.readObject(session, id: PIV.ObjectId.pivmanProtected),
              !data.isEmpty else { return nil }
        return try PivCrypto.children(data, tag: 0x88).first { $0.tag == 0x89 }?.value
    }

    static func writeProtectedKey(_ session: PIVSession, key: Data?) async throws {
        let value = PivCrypto.tlv(0x88, key.map { PivCrypto.tlv(0x89, $0) } ?? Data())
        try await session.putObject(value, objectId: PIV.ObjectId.pivmanProtected)
    }
}
