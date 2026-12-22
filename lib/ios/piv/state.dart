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
import '../../exception/cancellation_exception.dart';
import '../../exception/platform_exception_decoder.dart';
import '../../piv/models.dart';
import '../../piv/state.dart';
import '../state.dart';

const _channel = MethodChannel('com.yubico.authenticator/piv');
final _log = Logger('ios.piv.state');

const _fido2Capability = 0x200;
final _shownSlots = SlotId.values.map((slot) => slot.id).toSet();

class _Snapshot {
  final PivState piv;
  final List<PivSlot>? slots;

  /// Certificate PEMs by slot id.
  final Map<int, String>? certificates;
  final Map<String, dynamic>? result;

  _Snapshot(this.piv, this.slots, this.certificates, this.result);

  factory _Snapshot.fromJson(Map<String, dynamic> json, YubiKeyData device) {
    final state = json['state'] as Map<String, dynamic>;
    final pinMetadata = state['metadata']?['pin_metadata'];
    if (pinMetadata is Map<String, dynamic> &&
        state['supports_bio'] == true &&
        (device.info.config.enabledCapabilities[Transport.usb] ?? 0) &
                _fido2Capability ==
            0 &&
        !device.info.version.isAtLeast(5, 8)) {
      // The default PIN flag may be set incorrectly on BIO MPE when FIDO2 is
      // disabled, like on desktop and Android.
      pinMetadata['default_value'] = false;
    }
    final slots = (json['slots'] as List?)
        ?.cast<Map<String, dynamic>>()
        .where((slot) => _shownSlots.contains(slot['slot']))
        .toList();
    return _Snapshot(
      PivState.fromJson(state),
      slots?.map(PivSlot.fromJson).toList(),
      slots == null
          ? null
          : {
              for (final slot in slots)
                if (slot['certificate'] case final String pem)
                  slot['slot'] as int: pem,
            },
      json['result'] as Map<String, dynamic>?,
    );
  }
}

YubiKeyData _device(Ref ref, DevicePath devicePath) {
  final data = ref.read(currentDeviceDataProvider).value;
  if (data == null || data.node.path != devicePath) {
    throw PlatformException(
      code: 'device_changed',
      message: 'The displayed YubiKey has changed.',
    );
  }
  return data;
}

Future<String> _invokeRaw(String method, Map<String, Object?> arguments) async {
  try {
    final response = await _channel.invokeMethod<String>(method, arguments);
    if (response == null) {
      throw const FormatException('Missing iOS PIV response');
    }
    return response;
  } on PlatformException catch (error) {
    if (error.code == 'cancelled') throw CancellationException();
    throw error.decode();
  }
}

Future<_Snapshot> _invoke(
  String method,
  YubiKeyData device,
  Map<String, Object?> arguments,
) async => _Snapshot.fromJson(
  jsonDecode(
        await _invokeRaw(method, {
          ...arguments,
          'expectedDevice': iosExpectedDevice(device),
        }),
      )
      as Map<String, dynamic>,
  device,
);

/// Whether the user has asked to read PIV over NFC for a device.
///
/// NFC reads are only started by the user, never automatically.
final iosPivNfcReadRequestedProvider = StateProvider.autoDispose
    .family<bool, DevicePath>((ref, devicePath) => false);

final _sessionProvider = AsyncNotifierProvider.autoDispose
    .family<_IosPivSession, _Snapshot, DevicePath>(
      _IosPivSession.new,
      retry: (_, _) => null,
    );

/// Loading/error/data state of the PIV session, without exposing its data.
final iosPivSessionStatusProvider = Provider.autoDispose
    .family<AsyncValue<void>, DevicePath>(
      (ref, devicePath) =>
          ref.watch(_sessionProvider(devicePath)).whenData((_) {}),
    );

/// Reads PIV again, starting the first NFC read if none was requested yet.
///
/// The caller must watch [iosPivSessionStatusProvider] for [devicePath].
Future<void> refreshIosPiv(WidgetRef ref, DevicePath devicePath) async {
  final requested = ref.read(iosPivNfcReadRequestedProvider(devicePath));
  final session = ref.read(_sessionProvider(devicePath));
  if (!requested || session.isLoading) {
    ref.read(iosPivNfcReadRequestedProvider(devicePath).notifier).state = true;
    try {
      await ref.read(_sessionProvider(devicePath).future);
    } on CancellationException {
      if (ref.context.mounted) {
        ref.read(iosPivNfcReadRequestedProvider(devicePath).notifier).state =
            false;
      }
    }
    return;
  }
  await ref.read(_sessionProvider(devicePath).notifier).execute('get');
}

/// Every call is a separate connection, so the PIN and management key are
/// kept in memory and sent with each call that changes the YubiKey.
class _IosPivSession extends AsyncNotifier<_Snapshot> {
  _IosPivSession(this.devicePath);

  final DevicePath devicePath;
  String? _pin;
  String? _managementKey;
  bool _authenticated = false;

  @override
  Future<_Snapshot> build() async {
    final data = ref.read(currentDeviceDataProvider).value;
    if (data?.node.transport == Transport.nfc &&
        !ref.watch(iosPivNfcReadRequestedProvider(devicePath))) {
      // Stay loading until the user starts an NFC read.
      return await Completer<_Snapshot>().future;
    }
    try {
      return _remember(await _call('get'));
    } catch (error, stack) {
      if (error is! CancellationException) {
        _log.error('Failed to read PIV state', error, stack);
      }
      rethrow;
    }
  }

  Future<_Snapshot> _call(
    String method, [
    Map<String, Object?> arguments = const {},
  ]) async {
    try {
      return await _invoke(method, _device(ref, devicePath), {
        'pin': _pin,
        'managementKey': _managementKey,
        ...arguments,
      });
    } on PlatformException catch (error) {
      if (error.code == 'piv_auth_failed') {
        // The remembered PIN or key no longer works.
        _forget();
        final current = state.value;
        if (ref.mounted && current != null) {
          state = AsyncData(
            _Snapshot(
              current.piv.copyWith(authenticated: false),
              current.slots,
              current.certificates,
              current.result,
            ),
          );
        }
      }
      rethrow;
    }
  }

  void _forget() {
    _pin = null;
    _managementKey = null;
    _authenticated = false;
  }

  /// Keeps the slots when [next] doesn't include them, and shows the session
  /// as authenticated once the YubiKey has accepted the PIN or key.
  _Snapshot _remember(_Snapshot next) {
    _authenticated = _authenticated || next.piv.authenticated;
    final previous = state.value;
    return _Snapshot(
      next.piv.copyWith(authenticated: _authenticated),
      next.slots ?? previous?.slots,
      next.certificates ?? previous?.certificates,
      next.result,
    );
  }

  Future<_Snapshot> execute(
    String method, {
    Map<String, Object?> arguments = const {},
  }) async {
    final next = _remember(await _call(method, arguments));
    if (ref.mounted) state = AsyncData(next);
    return next;
  }

  void rememberPin(String pin) => _pin = pin;

  void rememberManagementKey(String key) => _managementKey = key;

  void replaceAfterReset(_Snapshot next) {
    _forget();
    state = AsyncData(_remember(next));
  }
}

PinVerificationStatus _pinStatus(_Snapshot snapshot) {
  final result = snapshot.result ?? const {};
  return switch (result['status']) {
    'success' => const PinVerificationStatus.success(),
    'invalid-pin' => PinVerificationStatus.failure(
      PivPinFailureReason.invalidPin(result['attemptsRemaining'] as int),
    ),
    'pin-complexity' => PinVerificationStatus.failure(
      const PivPinFailureReason.weakPin(),
    ),
    _ => throw FormatException('Invalid iOS PIV response: $result'),
  };
}

class IosPivStateNotifier extends PivStateNotifier {
  IosPivStateNotifier(super.devicePath);

  _IosPivSession get _session =>
      ref.read(_sessionProvider(devicePath).notifier);

  @override
  Future<PivState> build() async =>
      (await ref.watch(_sessionProvider(devicePath).future)).piv;

  /// Does not need a session, since reset can be started from Home.
  @override
  Future<void> reset() async {
    final next = await _invoke('reset', _device(ref, devicePath), const {});
    // Updating instead of reloading avoids a second NFC scan.
    if (ref.mounted && ref.exists(_sessionProvider(devicePath))) {
      _session.replaceAfterReset(next);
    }
  }

  @override
  Future<bool> authenticate(String managementKey) async {
    final next = await _session.execute(
      'authenticate',
      arguments: {'key': managementKey},
    );
    final authenticated = next.result?['status'] == true;
    if (authenticated) _session.rememberManagementKey(managementKey);
    return authenticated;
  }

  @override
  Future<void> setManagementKey(
    String managementKey, {
    ManagementKeyType managementKeyType = defaultManagementKeyType,
    bool storeKey = false,
  }) async {
    await _session.execute(
      'setManagementKey',
      arguments: {
        'key': managementKey,
        'keyType': managementKeyType.value,
        'storeKey': storeKey,
      },
    );
    _session.rememberManagementKey(managementKey);
  }

  @override
  Future<PinVerificationStatus> verifyPin(String pin) async {
    final status = _pinStatus(
      await _session.execute('verifyPin', arguments: {'pin': pin}),
    );
    if (status is PinSuccess) _session.rememberPin(pin);
    return status;
  }

  @override
  Future<PinVerificationStatus> changePin(String pin, String newPin) async {
    final status = _pinStatus(
      await _session.execute(
        'changePin',
        arguments: {'pin': pin, 'newPin': newPin},
      ),
    );
    if (status is PinSuccess) _session.rememberPin(newPin);
    return status;
  }

  @override
  Future<PinVerificationStatus> changePuk(String puk, String newPuk) async =>
      _pinStatus(
        await _session.execute(
          'changePuk',
          arguments: {'puk': puk, 'newPuk': newPuk},
        ),
      );

  @override
  Future<PinVerificationStatus> unblockPin(String puk, String newPin) async {
    final status = _pinStatus(
      await _session.execute(
        'unblockPin',
        arguments: {'puk': puk, 'newPin': newPin},
      ),
    );
    if (status is PinSuccess) _session.rememberPin(newPin);
    return status;
  }
}

class IosPivSlotsNotifier extends PivSlotsNotifier {
  IosPivSlotsNotifier(super.devicePath);

  _IosPivSession get _session =>
      ref.read(_sessionProvider(devicePath).notifier);

  @override
  Future<List<PivSlot>> build() async =>
      (await ref.watch(_sessionProvider(devicePath).future)).slots ?? const [];

  @override
  Future<PivExamineResult> examine(
    SlotId slot,
    String data, {
    String? password,
  }) async {
    final slots = ref.read(_sessionProvider(devicePath)).value?.slots;
    final result = jsonDecode(
      await _invokeRaw('examineFile', {
        'data': data,
        'password': password,
        // Lets a certificate be matched against the key in the slot.
        'publicKey': slots
            ?.where((s) => s.slot == slot)
            .firstOrNull
            ?.metadata
            ?.publicKey,
      }),
    );
    if (result['status'] == true) {
      return PivExamineResult.fromJson({'runtimeType': 'result', ...result});
    }
    return PivExamineResult.invalidPassword();
  }

  @override
  Future<bool> validateRfc4514(String value) async =>
      jsonDecode(
        await _invokeRaw('validateRfc4514', {'data': value}),
      )['status'] ==
      true;

  /// Comes from the last read, without connecting again.
  @override
  Future<(SlotMetadata?, String?)> read(SlotId slot) async {
    final snapshot = await ref.read(_sessionProvider(devicePath).future);
    final pivSlot = snapshot.slots?.where((s) => s.slot == slot).firstOrNull;
    return (pivSlot?.metadata, snapshot.certificates?[slot.id]);
  }

  @override
  Future<PivGenerateResult> generate(
    SlotId slot,
    KeyType keyType, {
    required PivGenerateParameters parameters,
    PinPolicy pinPolicy = PinPolicy.dfault,
    TouchPolicy touchPolicy = TouchPolicy.dfault,
    String? pin,
  }) async {
    final (type, subject, validFrom, validTo) = switch (parameters) {
      PivGeneratePublicKeyParameters() => (
        GenerateType.publicKey,
        null,
        null,
        null,
      ),
      PivGenerateCertificateParameters(
        :final subject,
        :final validFrom,
        :final validTo,
      ) =>
        (
          GenerateType.certificate,
          subject,
          dateFormatter.format(validFrom),
          dateFormatter.format(validTo),
        ),
      PivGenerateCsrParameters(:final subject) => (
        GenerateType.csr,
        subject,
        null,
        null,
      ),
    };
    final next = await _session.execute(
      'generate',
      arguments: {
        'slot': slot.hexId,
        'keyType': keyType.value,
        'pinPolicy': pinPolicy.value,
        'touchPolicy': touchPolicy.value,
        'subject': subject,
        'generateType': type.name,
        'validFrom': validFrom,
        'validTo': validTo,
        'pin': ?pin,
      },
    );
    return PivGenerateResult.fromJson({
      'generate_type': type.name,
      ...?next.result,
    });
  }

  @override
  Future<PivImportResult> import(
    SlotId slot,
    String data, {
    String? password,
    PinPolicy pinPolicy = PinPolicy.dfault,
    TouchPolicy touchPolicy = TouchPolicy.dfault,
  }) async {
    final next = await _session.execute(
      'importFile',
      arguments: {
        'slot': slot.hexId,
        'data': data,
        'password': password,
        'pinPolicy': pinPolicy.value,
        'touchPolicy': touchPolicy.value,
      },
    );
    return PivImportResult.fromJson(next.result!);
  }

  @override
  Future<void> delete(SlotId slot, bool deleteCert, bool deleteKey) async {
    await _session.execute(
      'delete',
      arguments: {
        'slot': slot.hexId,
        'deleteCert': deleteCert,
        'deleteKey': deleteKey,
      },
    );
  }

  @override
  Future<void> moveKey(
    SlotId source,
    SlotId destination,
    bool overwriteKey,
    bool includeCertificate,
  ) async {
    await _session.execute(
      'moveKey',
      arguments: {
        'slot': source.hexId,
        'destination': destination.hexId,
        'overwriteKey': overwriteKey,
        'includeCertificate': includeCertificate,
      },
    );
  }
}
