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
import 'package:flutter_test/flutter_test.dart';
import 'package:yubico_authenticator/app/models.dart';
import 'package:yubico_authenticator/app/state.dart';
import 'package:yubico_authenticator/ios/piv/state.dart';
import 'package:yubico_authenticator/management/models.dart';
import 'package:yubico_authenticator/piv/models.dart';
import 'package:yubico_authenticator/piv/state.dart';

final _deviceData = StateProvider<AsyncValue<YubiKeyData>>(
  (ref) => const AsyncLoading(),
);

class _CurrentDevice extends CurrentDeviceNotifier {
  @override
  DeviceNode? build() => ref.watch(_deviceData).value?.node;

  @override
  void setCurrentDevice(DeviceNode? device) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.yubico.authenticator/piv');
  final path = DevicePath(['ios', 'nfc', '123456']);
  final calls = <MethodCall>[];
  late ProviderContainer container;
  late FutureOr<String?> Function(MethodCall) handler;
  const publicKey =
      '-----BEGIN PUBLIC KEY-----\nAA==\n-----END PUBLIC KEY-----';
  const certificate =
      '-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----';
  final info = DeviceInfo.fromJson({
    'config': {
      // FIDO2 (0x200) disabled over USB.
      'enabled_capabilities': {'usb': 63, 'nfc': 63},
    },
    'version': [5, 7, 4],
    'serial': 123456,
    'form_factor': 1,
    'supported_capabilities': {'usb': 63, 'nfc': 63},
    'is_locked': false,
    'is_fips': false,
    'is_sky': false,
    'pin_complexity': false,
    'fips_capable': 0,
    'fips_approved': 0,
    'reset_blocked': 0,
    'version_qualifier': {
      'version': [5, 7, 4],
      'type': 2,
      'iteration': 0,
    },
  });

  String snapshot({
    bool authenticated = false,
    bool supportsBio = false,
    bool slots = true,
    Object? result,
  }) => jsonEncode({
    'state': {
      'version': [5, 7, 4],
      'authenticated': authenticated,
      'derived_key': false,
      'stored_key': false,
      'pin_attempts': 3,
      'supports_bio': supportsBio,
      'chuid': null,
      'ccc': null,
      'metadata': {
        'management_key_metadata': {
          'key_type': 10,
          'default_value': false,
          'touch_policy': 1,
        },
        'pin_metadata': {
          'default_value': true,
          'total_attempts': 3,
          'attempts_remaining': 3,
        },
        'puk_metadata': {
          'default_value': true,
          'total_attempts': 3,
          'attempts_remaining': 3,
        },
      },
    },
    'slots': slots
        ? [
            {
              'slot': 0x9a,
              'metadata': {
                'key_type': 17,
                'pin_policy': 2,
                'touch_policy': 1,
                'generated': true,
                'public_key': publicKey,
              },
              'cert_info': null,
              'public_key_match': null,
              'certificate': certificate,
            },
            // Not shown in the app.
            {
              'slot': 0xf9,
              'metadata': null,
              'cert_info': null,
              'public_key_match': null,
              'certificate': null,
            },
          ]
        : null,
    'result': result,
  });

  setUp(() {
    calls.clear();
    handler = (_) => snapshot();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return await handler(call);
        });
    container = ProviderContainer(
      overrides: [
        currentDeviceDataProvider.overrideWith((ref) => ref.watch(_deviceData)),
        currentDeviceProvider.overrideWith(_CurrentDevice.new),
        pivStateProvider.overrideWith2(IosPivStateNotifier.new),
        pivSlotsProvider.overrideWith2(IosPivSlotsNotifier.new),
      ],
    );
    container.read(_deviceData.notifier).state = AsyncData(
      YubiKeyData(DeviceNode.nfcReader(path, 'YubiKey'), 'YubiKey', info),
    );
    container.listen(iosPivNfcReadRequestedProvider(path), (_, _) {});
    container.listen(pivStateProvider(path), (_, _) {});
    container.listen(pivSlotsProvider(path), (_, _) {});
  });

  tearDown(() {
    container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> read() async {
    container.read(iosPivNfcReadRequestedProvider(path).notifier).state = true;
    await container.read(pivSlotsProvider(path).future);
  }

  PivStateNotifier state() => container.read(pivStateProvider(path).notifier);
  PivSlotsNotifier slots() => container.read(pivSlotsProvider(path).notifier);
  Map args(int index) => calls[index].arguments as Map;

  test('NFC is not read until requested', () async {
    await container.pump();
    expect(calls, isEmpty);
    expect(container.read(pivStateProvider(path)).isLoading, isTrue);

    await read();
    expect(calls.map((c) => c.method), ['get']);
    expect(container.read(pivSlotsProvider(path)).value!.map((s) => s.slot), [
      SlotId.authentication,
    ]);
  });

  test('accepted PIN and management key are sent with later calls', () async {
    await read();
    handler = (call) => snapshot(
      slots: false,
      result: {'status': call.method == 'authenticate' ? false : 'success'},
    );
    await state().authenticate('bad');
    await slots().delete(SlotId.authentication, true, false);
    expect(args(2)['managementKey'], isNull);

    handler = (call) => snapshot(
      authenticated: call.method == 'authenticate',
      slots: call.method == 'delete',
      result: {'status': call.method == 'authenticate' ? true : 'success'},
    );
    await state().authenticate('key');
    expect(await state().verifyPin('123456'), isA<PinSuccess>());
    await slots().delete(SlotId.authentication, true, false);
    expect(args(5)['managementKey'], 'key');
    expect(args(5)['pin'], '123456');
    expect(
      (await container.read(pivStateProvider(path).future)).authenticated,
      isTrue,
    );
  });

  test('invalid PIN reports attempts and is not remembered', () async {
    await read();
    handler = (_) => snapshot(
      slots: false,
      result: {'status': 'invalid-pin', 'attemptsRemaining': 2},
    );
    final status = await state().verifyPin('000000');
    expect((status as PinFailure).reason, PivPinFailureReason.invalidPin(2));

    handler = (_) => snapshot();
    await slots().delete(SlotId.authentication, true, false);
    expect(args(2)['pin'], isNull);
  });

  test('rejected credentials are forgotten', () async {
    await read();
    handler = (_) =>
        snapshot(authenticated: true, slots: false, result: {'status': true});
    await state().authenticate('key');

    handler = (_) =>
        throw PlatformException(code: 'piv_auth_failed', message: 'failed');
    await expectLater(
      slots().delete(SlotId.authentication, true, false),
      throwsA(isA<PlatformException>()),
    );
    expect(
      (await container.read(pivStateProvider(path).future)).authenticated,
      isFalse,
    );

    handler = (_) => snapshot();
    await slots().delete(SlotId.authentication, true, false);
    expect(args(3)['managementKey'], isNull);
  });

  test('slots are kept when a call does not read them', () async {
    await read();
    handler = (_) => snapshot(slots: false, result: {'status': 'success'});
    await state().verifyPin('123456');

    expect(container.read(pivSlotsProvider(path)).value, hasLength(1));
    final (metadata, cert) = await slots().read(SlotId.authentication);
    expect(metadata!.publicKey, publicKey);
    expect(cert, certificate);
    expect(calls, hasLength(2));
  });

  test('reset works without a read and forgets credentials', () async {
    await state().reset();
    expect(calls.map((c) => c.method), ['reset']);

    await read();
    handler = (_) =>
        snapshot(authenticated: true, slots: false, result: {'status': true});
    await state().authenticate('key');
    handler = (_) => snapshot();
    await state().reset();
    expect(
      (await container.read(pivStateProvider(path).future)).authenticated,
      isFalse,
    );
    await slots().delete(SlotId.authentication, true, false);
    expect(args(4)['managementKey'], isNull);
  });

  test('examine sends the public key of the slot', () async {
    await read();
    handler = (_) => jsonEncode({
      'status': true,
      'password': false,
      'key_type': null,
      'cert_info': null,
      'public_key_match': true,
    });
    final result = await slots().examine(SlotId.authentication, '00');
    expect(args(1)['publicKey'], publicKey);
    expect((result as PivExamineResultResult).publicKeyMatch, isTrue);

    handler = (_) => jsonEncode({'status': false});
    expect(
      await slots().examine(SlotId.signature, '00', password: 'x'),
      isA<PivExamineResultInvalidPassword>(),
    );
    expect(args(2)['publicKey'], isNull);
  });

  test('default PIN is not trusted on BIO keys without FIDO2', () async {
    handler = (_) => snapshot(supportsBio: true);
    await read();
    expect(
      container
          .read(pivStateProvider(path))
          .value!
          .metadata!
          .pinMetadata
          .defaultValue,
      isFalse,
    );
  });
}
