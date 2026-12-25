/*
 * Copyright (C) 2026 Yubico.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *       http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yubico_authenticator/app/models.dart';
import 'package:yubico_authenticator/app/state.dart';
import 'package:yubico_authenticator/core/models.dart';
import 'package:yubico_authenticator/desktop/models.dart';
import 'package:yubico_authenticator/generated/l10n/app_localizations.dart';
import 'package:yubico_authenticator/generated/l10n/app_localizations_en.dart';
import 'package:yubico_authenticator/oath/keys.dart' as keys;
import 'package:yubico_authenticator/oath/models.dart';
import 'package:yubico_authenticator/oath/state.dart';
import 'package:yubico_authenticator/oath/views/manage_password_dialog.dart';
import 'package:yubico_authenticator/oath/views/unlock_form.dart';

final _devicePath = DevicePath(['devices', '12345678']);

OathState _oathState({required bool locked}) => OathState(
  'device',
  const Version(5, 4, 3),
  hasKey: true,
  remembered: false,
  locked: locked,
  keystore: KeystoreState.allowed,
);

/// Rejects every password, or fails with [error] when there is one.
class _FakeOathStateNotifier extends OathStateNotifier {
  final Object? error;

  _FakeOathStateNotifier(super.devicePath, this.error);

  bool _reject() => error != null ? throw error! : false;

  @override
  Future<OathState> build() async => _oathState(locked: true);

  @override
  Future<(bool, bool)> unlock(String password, {bool remember = false}) async =>
      (_reject(), false);

  @override
  Future<bool> setPassword(String? current, String password) async => _reject();

  @override
  Future<bool> unsetPassword(String current) async => _reject();

  @override
  Future<void> reset() => throw UnimplementedError();

  @override
  Future<void> forgetPassword() => throw UnimplementedError();
}

void main() {
  final l10n = AppLocalizationsEn();
  final connectionError = RpcResponse.error(
    'device-error',
    'Connection error: Transport error: card reset',
    {},
  );

  Future<void> pump(WidgetTester tester, Widget child, Object? error) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentDeviceDataProvider.overrideWithValue(const AsyncLoading()),
          oathStateProvider.overrideWith2(
            (devicePath) => _FakeOathStateNotifier(devicePath, error),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: child),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Key key) async {
    await tester.tap(find.byKey(key));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> expectResult(
    WidgetTester tester, {
    required String shown,
    required String notShown,
  }) async {
    expect(find.text(shown), findsOneWidget);
    expect(find.text(notShown), findsNothing);
    // Let the message appear, time out and disappear.
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
  }

  for (final (name, error) in [
    ('a rejected password', null),
    ('a connection error', connectionError),
  ]) {
    final failed = l10n.p_operation_failed_try_again;

    testWidgets('unlock form reports $name', (tester) async {
      final wrong = l10n.s_wrong_password;
      await pump(
        tester,
        UnlockForm(_devicePath, keystore: KeystoreState.allowed),
        error,
      );
      await tester.enterText(find.byKey(keys.passwordField), 'password');
      await tap(tester, keys.unlockButton);
      await expectResult(
        tester,
        shown: error == null ? wrong : failed,
        notShown: error == null ? failed : wrong,
      );
    });

    for (final (action, button) in [
      ('set', keys.savePasswordButton),
      ('remove', keys.removePasswordButton),
    ]) {
      testWidgets('$action password reports $name', (tester) async {
        final wrong = l10n.p_wrong_password;
        await pump(
          tester,
          ManagePasswordDialog(_devicePath, _oathState(locked: false)),
          error,
        );
        await tester.enterText(find.byKey(keys.currentPasswordField), 'old');
        await tester.enterText(find.byKey(keys.newPasswordField), 'new');
        await tester.enterText(find.byKey(keys.confirmPasswordField), 'new');
        await tester.pump();
        await tap(tester, button);
        await expectResult(
          tester,
          shown: error == null ? wrong : failed,
          notShown: error == null ? failed : wrong,
        );
      });
    }
  }
}
