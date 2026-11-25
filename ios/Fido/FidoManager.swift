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
/// plus the passkeys when a valid PIN is given. Dart keeps the PIN in memory.
@MainActor
final class FidoManager {
    static let channelName = "com.yubico.authenticator/fido"
    private static let methods: Set<String> = [
        "get", "unlock", "setPin", "deleteCredential", "enableEnterpriseAttestation", "reset",
    ]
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
        guard Self.methods.contains(call.method) else {
            return result(FlutterMethodNotImplemented)
        }
        let method = call.method
        let args = call.arguments as? [String: Any] ?? [:]
        Task {
            do {
                let outcome = try await managementManager.runApplicationOperation(
                    expectedDevice: args["expectedDevice"],
                    capability: .fido2
                ) { connection, scpKeyParams in
                    try await FidoController.execute(
                        method,
                        args: args,
                        connection: connection,
                        scpKeyParams: scpKeyParams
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
        scpKeyParams: SCPKeyParams?
    ) async throws -> String {
        let session = try await CTAP2.Session.makeSession(connection: connection, scpKeyParams: scpKeyParams)
        var pin = args["pin"] as? String
        var result: Any = NSNull()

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
            } catch {
                result = try await pinFailure(error, session: session)
            }
        case "reset":
            try await session.reset().value
            pin = nil
        default:
            break
        }

        var info = try await session.getInfo()
        var token: CTAP2.Token?
        if let pin, info.options.clientPin == true {
            do {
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
        default:
            break
        }

        var credentials: [[String: Any]]?
        if let token, supportsCredentialManagement(info) {
            credentials = try await listCredentials(session, token: token)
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
                        // Hides "remember PIN"; iOS does not store a read-only token.
                        "perCredMgmtRO": false,
                    ],
                    "min_pin_length": Int(info.minPinLength ?? 4),
                    "force_pin_change": info.forcePinChange ?? false,
                    "remaining_disc_creds": info.remainingDiscoverableCredentials.map { Int($0) as Any } ?? NSNull(),
                ],
                "unlocked": token != nil,
                "unlocked_read": token != nil,
                "pin_retries": retries.map { $0 as Any } ?? NSNull(),
            ],
            "credentials": credentials.map { $0 as Any } ?? NSNull(),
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

    private static func listCredentials(
        _ session: CTAP2.Session,
        token: CTAP2.Token
    ) async throws -> [[String: Any]] {
        let management = try await session.credentialManagement(token: token)
        var credentials: [[String: Any]] = []
        for try await rp in management.rps {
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

private enum FidoError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .message(message): message
        }
    }
}
