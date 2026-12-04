/*
 * Copyright (C) 2026 Yubico.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *       http://www.apache.org/licenses/LICENSE-2.0
 */

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:logging/logging.dart';

import '../../app/logging.dart';
import '../../app/models.dart';
import '../../app/state.dart';
import '../../core/models.dart';
import '../../desktop/models.dart';
import '../../exception/cancellation_exception.dart';
import '../../exception/platform_exception_decoder.dart';
import '../../fido/models.dart';
import '../../fido/state.dart';
import '../state.dart';

const _channel = MethodChannel('com.yubico.authenticator/fido');
final _log = Logger('ios.fido.state');

class _Snapshot {
  final FidoState fido;
  final List<FidoCredential>? credentials;
  final List<Fingerprint>? fingerprints;
  final Map<String, dynamic>? result;

  _Snapshot.fromJson(Map<String, dynamic> json)
    : fido = FidoState.fromJson(json['state'] as Map<String, dynamic>),
      credentials = (json['credentials'] as List?)
          ?.map((c) => FidoCredential.fromJson(c as Map<String, dynamic>))
          .toList(),
      fingerprints = (json['fingerprints'] as List?)
          ?.map((f) => Fingerprint.fromJson(f as Map<String, dynamic>))
          .toList(),
      result = json['result'] as Map<String, dynamic>?;
}

/// iOS reaches FIDO over USB through the smart card interface only. Firmware
/// 5.8+ reports it as this capability bit, which must also be enabled.
const _fidoCcidCapability = 0x1000;

/// Whether FIDO can be used with [data] on iOS.
bool iosSupportsFido(YubiKeyData data) =>
    data.node.transport != Transport.usb ||
    (data.info.config.enabledCapabilities[Transport.usb] ?? 0) &
            _fidoCcidCapability !=
        0;

Map<String, Object?> _expectedDevice(Ref ref, DevicePath devicePath) {
  final data = ref.read(currentDeviceDataProvider).value;
  if (data == null || data.node.path != devicePath) {
    throw PlatformException(
      code: 'device_changed',
      message: 'The displayed YubiKey has changed.',
    );
  }
  // Older keys never answer CTAP over USB smart card, so don't send it.
  if (!iosSupportsFido(data)) {
    throw PlatformException(
      code: 'fido_usb_unsupported',
      message: 'FIDO over the USB smart card interface is not available.',
    );
  }
  return iosExpectedDevice(data);
}

Future<_Snapshot> _invoke(String method, Map<String, Object?> arguments) async {
  try {
    final response = await _channel.invokeMethod<String>(method, arguments);
    if (response == null) {
      throw const FormatException('Missing iOS FIDO response');
    }
    return _Snapshot.fromJson(jsonDecode(response) as Map<String, dynamic>);
  } on PlatformException catch (error) {
    if (error.code == 'cancelled') throw CancellationException();
    throw error.decode();
  }
}

/// Whether the user has asked to read FIDO over NFC for a device.
///
/// NFC reads are only started by the user, never automatically.
final iosFidoNfcReadRequestedProvider = StateProvider.autoDispose
    .family<bool, DevicePath>((ref, devicePath) => false);

final _sessionProvider = AsyncNotifierProvider.autoDispose
    .family<_IosFidoSession, _Snapshot, DevicePath>(
      _IosFidoSession.new,
      retry: (_, _) => null,
    );

/// Loading/error/data state of the FIDO session, without exposing its data.
final iosFidoSessionStatusProvider = Provider.autoDispose
    .family<AsyncValue<void>, DevicePath>(
      (ref, devicePath) =>
          ref.watch(_sessionProvider(devicePath)).whenData((_) {}),
    );

/// Reads FIDO again, starting the first NFC read if none was requested yet.
///
/// The caller must watch [iosFidoSessionStatusProvider] for [devicePath].
Future<void> refreshIosFido(WidgetRef ref, DevicePath devicePath) async {
  final requested = ref.read(iosFidoNfcReadRequestedProvider(devicePath));
  final session = ref.read(_sessionProvider(devicePath));
  if (!requested || session.isLoading) {
    ref.read(iosFidoNfcReadRequestedProvider(devicePath).notifier).state = true;
    try {
      await ref.read(_sessionProvider(devicePath).future);
    } on CancellationException {
      if (ref.context.mounted) {
        ref.read(iosFidoNfcReadRequestedProvider(devicePath).notifier).state =
            false;
      }
    }
    return;
  }
  await ref.read(_sessionProvider(devicePath).notifier).execute('get');
}

class _IosFidoSession extends AsyncNotifier<_Snapshot> {
  _IosFidoSession(this.devicePath);

  final DevicePath devicePath;

  /// The verified PIN, kept in memory only while the session is in use.
  String? _pin;

  @override
  Future<_Snapshot> build() async {
    final data = ref.read(currentDeviceDataProvider).value;
    if (data?.node.transport == Transport.nfc &&
        !ref.watch(iosFidoNfcReadRequestedProvider(devicePath))) {
      // Stay loading until the user starts an NFC read.
      return await Completer<_Snapshot>().future;
    }
    try {
      return _remember(await _call('get'));
    } catch (error, stack) {
      if (error is! CancellationException) {
        _log.error('Failed to read FIDO state', error, stack);
      }
      rethrow;
    }
  }

  Future<_Snapshot> _call(
    String method, [
    Map<String, Object?> arguments = const {},
  ]) => _invoke(method, {
    'pin': _pin,
    ...arguments,
    'expectedDevice': _expectedDevice(ref, devicePath),
  });

  /// Keeps [newPin] if it was accepted, and forgets the PIN once it no longer
  /// unlocks the key, e.g. after a reset.
  _Snapshot _remember(_Snapshot next, {String? newPin}) {
    if (!next.fido.unlocked) {
      _pin = null;
    } else if (newPin != null && next.result?['success'] == true) {
      _pin = newPin;
    }
    return next;
  }

  Future<_Snapshot> execute(
    String method, {
    Map<String, Object?> arguments = const {},
    String? newPin,
  }) async {
    final next = _remember(await _call(method, arguments), newPin: newPin);
    if (ref.mounted) state = AsyncData(next);
    return next;
  }

  void replace(_Snapshot next) {
    state = AsyncData(_remember(next));
  }
}

PinResult _pinResult(_Snapshot snapshot) {
  final result = snapshot.result ?? const {};
  if (result['success'] == true) return PinResult.success();
  if (result['pinViolation'] == true) {
    return PinResult.failed(const FidoPinFailureReason.weakPin());
  }
  return PinResult.failed(
    FidoPinFailureReason.invalidPin(
      result['pinRetries'] as int? ?? 0,
      result['authBlocked'] == true,
    ),
  );
}

class IosFidoStateNotifier extends FidoStateNotifier {
  IosFidoStateNotifier(super.devicePath);

  _IosFidoSession get _session =>
      ref.read(_sessionProvider(devicePath).notifier);

  @override
  Future<FidoState> build() async =>
      (await ref.watch(_sessionProvider(devicePath).future)).fido;

  /// Does not need a session, since reset can be started from Home.
  @override
  Stream<InteractionEvent> reset() {
    final controller = StreamController<InteractionEvent>();
    controller.onListen = () async {
      try {
        final arguments = {'expectedDevice': _expectedDevice(ref, devicePath)};
        controller.add(InteractionEvent.wait);
        final next = await _invoke('reset', arguments);
        // Updating instead of reloading avoids a second NFC scan.
        if (ref.mounted && ref.exists(_sessionProvider(devicePath))) {
          _session.replace(next);
        }
      } catch (error, stack) {
        controller.addError(error, stack);
      }
      await controller.close();
    };
    return controller.stream;
  }

  @override
  Future<PinResult> setPin(String newPin, {String? oldPin}) async => _pinResult(
    await _session.execute(
      'setPin',
      arguments: {'currentPin': oldPin, 'newPin': newPin},
      newPin: newPin,
    ),
  );

  @override
  Future<PinResult> unlock(String pin, {bool remember = false}) async =>
      _pinResult(
        await _session.execute(
          'unlock',
          arguments: {'pin': pin, 'remember': remember},
          newPin: pin,
        ),
      );

  @override
  Future<void> enableEnterpriseAttestation() async {
    await _session.execute('enableEnterpriseAttestation');
  }
}

class IosFidoCredentialsNotifier extends FidoCredentialsNotifier {
  IosFidoCredentialsNotifier(super.devicePath);

  @override
  Future<List<FidoCredential>> build() async =>
      (await ref.watch(_sessionProvider(devicePath).future)).credentials ??
      const [];

  @override
  Future<void> deleteCredential(FidoCredential credential) async {
    await ref
        .read(_sessionProvider(devicePath).notifier)
        .execute(
          'deleteCredential',
          arguments: {'credentialId': credential.credentialId},
        );
  }
}

class IosFidoFingerprintsNotifier extends FidoFingerprintsNotifier {
  IosFidoFingerprintsNotifier(super.devicePath);

  _IosFidoSession get _session =>
      ref.read(_sessionProvider(devicePath).notifier);

  @override
  Future<List<Fingerprint>> build() async =>
      (await ref.watch(_sessionProvider(devicePath).future)).fingerprints ??
      const [];

  /// Capture events are sent back on the channel while the call runs.
  @override
  Stream<FingerprintEvent> registerFingerprint({String? name}) {
    final controller = StreamController<FingerprintEvent>();
    var running = true;
    controller.onListen = () async {
      _channel.setMethodCallHandler((call) async {
        if (call.method != 'fingerprintEvent') return;
        final event = jsonDecode(call.arguments as String);
        controller.add(switch (event['status']) {
          'capture' => FingerprintEvent.capture(event['remaining'] as int),
          _ => FingerprintEvent.error(event['code'] as int),
        });
      });
      try {
        final next = await _session.execute(
          'registerFingerprint',
          arguments: {'name': name},
        );
        final result = next.result ?? const {};
        if (result['success'] == true) {
          controller.add(
            FingerprintEvent.complete(Fingerprint.fromJson(result)),
          );
        } else if (result['status'] != 'user-cancelled') {
          final status = result['status'] as String;
          throw RpcError(status, 'Platform error: $status', {});
        }
      } catch (error, stack) {
        controller.addError(error, stack);
      } finally {
        running = false;
        _channel.setMethodCallHandler(null);
        await controller.close();
      }
    };
    controller.onCancel = () async {
      if (running) await _channel.invokeMethod('cancelRegisterFingerprint');
    };
    return controller.stream;
  }

  @override
  Future<Fingerprint> renameFingerprint(
    Fingerprint fingerprint,
    String name,
  ) async {
    await _session.execute(
      'renameFingerprint',
      arguments: {'templateId': fingerprint.templateId, 'name': name},
    );
    return fingerprint.copyWith(name: name);
  }

  @override
  Future<void> deleteFingerprint(Fingerprint fingerprint) async {
    await _session.execute(
      'deleteFingerprint',
      arguments: {'templateId': fingerprint.templateId},
    );
  }
}
