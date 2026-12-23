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
import 'package:yubico_authenticator/generated/l10n/app_localizations.dart';
import 'package:yubico_authenticator/generated/l10n/app_localizations_en.dart';
import 'package:yubico_authenticator/oath/keys.dart' as keys;
import 'package:yubico_authenticator/oath/models.dart';
import 'package:yubico_authenticator/oath/views/rename_account_dialog.dart';

Future<List<(String?, String)>> _pumpAndSubmit(
  WidgetTester tester, {
  required List<(String?, String)> existing,
  required String issuer,
  required String name,
}) async {
  final calls = <(String?, String)>[];
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RenameAccountDialog(
          devicePath: DevicePath(['devices', '1234']),
          issuer: 'Example',
          name: 'bob',
          oathType: OathType.totp,
          existing: existing,
          rename: (issuer, name) async {
            calls.add((issuer, name));
            return null;
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(keys.issuerField), issuer);
  await tester.enterText(find.byKey(keys.nameField), name);
  await tester.tap(find.byKey(keys.saveButton));
  await tester.pumpAndSettle();
  return calls;
}

void main() {
  final l10n = AppLocalizationsEn();

  testWidgets('rejects a name already used by an account with an issuer', (
    tester,
  ) async {
    final calls = await _pumpAndSubmit(
      tester,
      existing: [('Example', 'alice'), ('Example', 'bob')],
      issuer: 'Example',
      name: 'alice',
    );
    expect(calls, isEmpty);
    expect(find.text(l10n.l_name_already_exists), findsOneWidget);
  });

  testWidgets('rejects a name already used by an account without an issuer', (
    tester,
  ) async {
    final calls = await _pumpAndSubmit(
      tester,
      existing: [(null, 'alice'), ('Example', 'bob')],
      issuer: '',
      name: 'alice',
    );
    expect(calls, isEmpty);
    expect(find.text(l10n.l_name_already_exists), findsOneWidget);
  });
}
