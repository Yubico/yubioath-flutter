import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app/app.dart';
import '../app/features.dart' as features;
import '../app/models.dart';
import '../app/state.dart';
import '../core/state.dart';
import '../fido/state.dart';
import '../management/state.dart';
import '../oath/state.dart';
import 'fido/state.dart';
import 'management/state.dart';
import 'oath/state.dart';
import 'qr_scanner.dart';
import 'scaffold.dart';
import 'state.dart';

Future<Widget> initialize() async {
  final preferences = await SharedPreferences.getInstance();
  final localeStatus = await loadLocaleStatus();

  return ProviderScope(
    overrides: [
      prefProvider.overrideWithValue(preferences),
      localeStatusProvider.overrideWithValue(localeStatus),
      supportedThemesProvider.overrideWith((ref) => ThemeMode.values),
      supportedSectionsProvider.overrideWithValue(const [
        Section.home,
        Section.accounts,
        Section.fingerprints,
        Section.passkeys,
        Section.certificates,
        Section.slots,
        Section.settings,
      ]),
      featureFlagProvider.overrideWith(
        (ref) => FeatureFlagsNotifier()
          ..loadConfig({features.piv.path: false, features.otp.path: false}),
      ),
      attachedDevicesProvider.overrideWith(IosAttachedDevicesNotifier.new),
      currentDeviceDataProvider.overrideWith(
        (ref) => ref.watch(iosYubikeyProvider),
      ),
      currentDeviceProvider.overrideWith(IosCurrentDeviceNotifier.new),
      currentSectionProvider.overrideWith(iosCurrentSectionNotifier),
      clipboardProvider.overrideWith((ref) => ref.watch(iosClipboardProvider)),
      managementStateProvider.overrideWith2(IosManagementStateNotifier.new),
      oathStateProvider.overrideWith2(IosOathStateNotifier.new),
      credentialListProvider.overrideWith(buildIosCredentialList),
      fidoStateProvider.overrideWith2(IosFidoStateNotifier.new),
      credentialProvider.overrideWith2(IosFidoCredentialsNotifier.new),
      fingerprintProvider.overrideWith2(IosFidoFingerprintsNotifier.new),
      qrScannerProvider.overrideWith(
        (ref) => IosQrScanner(ref.watch(withContextProvider)),
      ),
    ],
    child: const YubicoAuthenticatorApp(page: IOSScaffoldPage()),
  );
}
