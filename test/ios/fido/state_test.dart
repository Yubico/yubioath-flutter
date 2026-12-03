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
import 'package:yubico_authenticator/fido/models.dart';
import 'package:yubico_authenticator/fido/state.dart';
import 'package:yubico_authenticator/ios/fido/state.dart';
import 'package:yubico_authenticator/management/models.dart';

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
  const channel = MethodChannel('com.yubico.authenticator/fido');
  final path = DevicePath(['ios', 'nfc', '123456']);
  final calls = <MethodCall>[];
  late ProviderContainer container;
  late FutureOr<String?> Function(MethodCall) handler;
  final info = DeviceInfo.fromJson({
    'config': {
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

  String snapshot({bool unlocked = false, Object? result}) => jsonEncode({
    'state': {
      'info': {
        'options': {'clientPin': true, 'credMgmt': true},
        'min_pin_length': 4,
      },
      'unlocked': unlocked,
      'unlocked_read': unlocked,
      'pin_retries': 8,
    },
    'credentials': unlocked
        ? [
            {
              'rp_id': 'example.com',
              'credential_id': 'abcd',
              'user_id': '01',
              'user_name': 'user',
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
        fidoStateProvider.overrideWith2(IosFidoStateNotifier.new),
        credentialProvider.overrideWith2(IosFidoCredentialsNotifier.new),
      ],
    );
    container.read(_deviceData.notifier).state = AsyncData(
      YubiKeyData(DeviceNode.nfcReader(path, 'YubiKey'), 'YubiKey', info),
    );
    container.listen(iosFidoNfcReadRequestedProvider(path), (_, _) {});
    container.listen(fidoStateProvider(path), (_, _) {});
    container.listen(credentialProvider(path), (_, _) {});
  });

  tearDown(() {
    container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  void request() =>
      container.read(iosFidoNfcReadRequestedProvider(path).notifier).state =
          true;

  test('NFC is not read until requested', () async {
    await container.pump();
    expect(calls, isEmpty);
    expect(container.read(fidoStateProvider(path)).isLoading, isTrue);

    request();
    await container.read(fidoStateProvider(path).future);
    expect(calls.map((c) => c.method), ['get']);
  });

  test('unlocked PIN is reused until the key reports locked', () async {
    request();
    await container.read(fidoStateProvider(path).future);

    handler = (_) => snapshot(unlocked: true, result: {'success': true});
    final result = await container
        .read(fidoStateProvider(path).notifier)
        .unlock('1234');
    expect(result, isA<PinResultSuccess>());
    expect(await container.read(credentialProvider(path).future), hasLength(1));

    handler = (_) => snapshot();
    final credential = container.read(credentialProvider(path)).value!.single;
    await container
        .read(credentialProvider(path).notifier)
        .deleteCredential(credential);
    expect((calls.last.arguments as Map)['pin'], '1234');
    expect((calls.last.arguments as Map)['credentialId'], 'abcd');

    await container
        .read(fidoStateProvider(path).notifier)
        .enableEnterpriseAttestation();
    expect((calls.last.arguments as Map)['pin'], isNull);
  });

  test('remember PIN is passed to the key', () async {
    request();
    await container.read(fidoStateProvider(path).future);
    handler = (_) => snapshot(unlocked: true, result: {'success': true});
    await container
        .read(fidoStateProvider(path).notifier)
        .unlock('1234', remember: true);
    expect(calls.last.method, 'unlock');
    expect((calls.last.arguments as Map)['remember'], isTrue);
  });

  test('wrong PIN reports remaining retries', () async {
    request();
    await container.read(fidoStateProvider(path).future);
    handler = (_) => snapshot(
      result: {'success': false, 'pinRetries': 3, 'authBlocked': true},
    );
    final result = await container
        .read(fidoStateProvider(path).notifier)
        .unlock('0000');
    expect(result, PinResult.failed(FidoPinFailureReason.invalidPin(3, true)));
  });

  test('reset updates the open session without another read', () async {
    request();
    await container.read(fidoStateProvider(path).future);
    handler = (_) => snapshot(result: null);
    final events = await container
        .read(fidoStateProvider(path).notifier)
        .reset()
        .toList();
    expect(events, [InteractionEvent.wait]);
    await container.pump();
    expect(calls.map((c) => c.method), ['get', 'reset']);
  });
}
