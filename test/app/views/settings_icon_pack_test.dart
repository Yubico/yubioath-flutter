import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yubico_authenticator/app/icon_provider/icon_cache.dart';
import 'package:yubico_authenticator/app/icon_provider/icon_pack.dart';
import 'package:yubico_authenticator/app/icon_provider/icon_pack_dialog.dart';
import 'package:yubico_authenticator/app/icon_provider/icon_pack_manager.dart';
import 'package:yubico_authenticator/app/models.dart';
import 'package:yubico_authenticator/app/state.dart';
import 'package:yubico_authenticator/app/views/settings_page.dart';
import 'package:yubico_authenticator/core/state.dart';
import 'package:yubico_authenticator/generated/l10n/app_localizations.dart';
import 'package:yubico_authenticator/generated/l10n/app_localizations_en.dart';
import 'package:yubico_authenticator/widgets/file_drop_target.dart';

base class _PickedFile extends PlatformFile {
  _PickedFile(this.uri);

  @override
  final Uri uri;

  @override
  String get name => uri.pathSegments.last;

  @override
  Never get xFile => throw UnimplementedError();

  @override
  Never lengthSync() => throw UnimplementedError();

  @override
  Never length() => throw UnimplementedError();

  @override
  Never readAsBytes() => throw UnimplementedError();

  @override
  Never readAsByteStream() => throw UnimplementedError();
}

class _TestFilePicker extends FilePickerPlatform {
  Completer<PlatformFile?>? pendingPick;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) {
    final completer = Completer<PlatformFile?>();
    pendingPick = completer;
    return completer.future;
  }
}

class _FakeIconPackManager extends IconPackManager {
  final List<String> importedPaths = [];
  int removeCount = 0;
  bool importResult = true;
  bool removeResult = true;
  String? errorToSet;
  Completer<bool>? importCompleter;
  Completer<bool>? removeCompleter;
  IconPack importedPack;

  _FakeIconPackManager({IconPack? initialPack, IconPack? importedPack})
    : importedPack =
          importedPack ??
          IconPack(
            uuid: 'imported-uuid',
            name: 'Imported pack',
            version: 2,
            directory: Directory.systemTemp,
            icons: const [],
          ),
      super(IconCache(IconCacheMem(), IconCacheFs())) {
    state = AsyncValue.data(initialPack);
  }

  @override
  String? get lastError => _fakeLastError;
  String? _fakeLastError;

  @override
  void readPack() {}

  @override
  Future<bool> importPack(AppLocalizations l10n, String filePath) async {
    importedPaths.add(filePath);
    state = const AsyncValue.loading();
    final result = importCompleter != null
        ? await importCompleter!.future
        : importResult;
    if (result) {
      _fakeLastError = null;
      state = AsyncValue.data(importedPack);
    } else {
      _fakeLastError = errorToSet;
      state = AsyncValue.error(errorToSet ?? 'Import failed', StackTrace.empty);
    }
    return result;
  }

  @override
  Future<bool> removePack() async {
    removeCount++;
    final result = removeCompleter != null
        ? await removeCompleter!.future
        : removeResult;
    state = const AsyncValue.data(null);
    return result;
  }
}

class _NoDevices extends AttachedDevicesNotifier {
  @override
  List<DeviceNode> build() => [];
}

class _NoCurrentDevice extends CurrentDeviceNotifier {
  @override
  DeviceNode? build() => null;

  @override
  void setCurrentDevice(DeviceNode? device) => state = device;
}

class _SettingsSection extends CurrentSectionNotifier {
  _SettingsSection() : super(Section.settings);

  @override
  void setCurrentSection(Section section) => state = section;
}

class _ContextHost extends ConsumerWidget {
  final Widget child;

  const _ContextHost({required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen<Function(BuildContext)?>(contextConsumer, (previous, next) {
      next?.call(context);
    });
    return child;
  }
}

final _existingPack = IconPack(
  uuid: 'existing-uuid',
  name: 'Existing pack',
  version: 1,
  directory: Directory.systemTemp,
  icons: const [],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  late SharedPreferences prefs;
  late FilePickerPlatform originalPicker;
  late _TestFilePicker picker;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    originalPicker = FilePickerPlatform.instance;
    picker = _TestFilePicker();
    FilePickerPlatform.instance = picker;
  });

  tearDown(() {
    FilePickerPlatform.instance = originalPicker;
  });

  Future<void> pumpSettings(
    WidgetTester tester,
    _FakeIconPackManager manager,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          prefProvider.overrideWithValue(prefs),
          supportedThemesProvider.overrideWith((ref) => ThemeMode.values),
          localeStatusProvider.overrideWithValue(const {}),
          attachedDevicesProvider.overrideWith(_NoDevices.new),
          currentDeviceProvider.overrideWith(_NoCurrentDevice.new),
          currentDeviceDataProvider.overrideWithValue(const AsyncLoading()),
          currentSectionProvider.overrideWith((ref) => _SettingsSection()),
          featureProvider.overrideWithValue((_) => true),
          iconPackProvider.overrideWith((ref) => manager),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const _ContextHost(child: SettingsPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(l10n.s_custom_icons));
    await tester.pumpAndSettle();
  }

  Future<void> pumpDialogHost(
    WidgetTester tester,
    _FakeIconPackManager manager,
    ValueNotifier<bool> showDialogBody,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [iconPackProvider.overrideWith((ref) => manager)],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: _ContextHost(
            child: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: showDialogBody,
                builder: (context, visible, _) =>
                    visible ? const IconPackDialog() : const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> flushToast(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'imports icon pack after settings detail view unmounts while file picker is open',
    (tester) async {
      final manager = _FakeIconPackManager();
      await pumpSettings(tester, manager);

      expect(find.text(l10n.s_load_icon_pack), findsOneWidget);
      await tester.tap(find.text(l10n.s_load_icon_pack));
      await tester.pump();
      expect(picker.pendingPick, isNotNull);

      // Shrinking below 800px hides AppPage's detail panel and unmounts _IconsViewState.
      tester.view.physicalSize = const Size(600, 800);
      await tester.pump();
      expect(find.text(l10n.s_load_icon_pack), findsNothing);

      final pickedFile = _PickedFile(Uri.file('/tmp/aegis-icons.zip'));
      picker.pendingPick!.complete(pickedFile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, [pickedFile.path]);
      expect(find.text(l10n.l_icon_pack_imported), findsOneWidget);

      // Expanding again shows the newly imported icon pack.
      tester.view.physicalSize = const Size(1000, 800);
      await tester.pump();
      expect(find.text(l10n.s_replace_icon_pack), findsOneWidget);
      expect(find.text('Imported pack (2)'), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'replaces existing icon pack after settings detail view unmounts while file picker is open',
    (tester) async {
      final manager = _FakeIconPackManager(initialPack: _existingPack);
      await pumpSettings(tester, manager);

      expect(find.text(l10n.s_replace_icon_pack), findsOneWidget);
      await tester.tap(find.text(l10n.s_replace_icon_pack));
      await tester.pump();
      expect(picker.pendingPick, isNotNull);

      tester.view.physicalSize = const Size(600, 800);
      await tester.pump();
      expect(find.text(l10n.s_replace_icon_pack), findsNothing);

      final pickedFile = _PickedFile(Uri.file('/tmp/replacement-icons.zip'));
      picker.pendingPick!.complete(pickedFile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, [pickedFile.path]);
      expect(find.text(l10n.l_icon_pack_imported), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'reports import failure after settings detail view unmounts while file picker is open',
    (tester) async {
      final manager = _FakeIconPackManager()
        ..importResult = false
        ..errorToSet = 'Invalid archive';
      await pumpSettings(tester, manager);

      await tester.tap(find.text(l10n.s_load_icon_pack));
      await tester.pump();

      tester.view.physicalSize = const Size(600, 800);
      await tester.pump();

      final pickedFile = _PickedFile(Uri.file('/tmp/invalid.zip'));
      picker.pendingPick!.complete(pickedFile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, [pickedFile.path]);
      expect(
        find.text(l10n.l_import_icon_pack_failed('Invalid archive')),
        findsOneWidget,
      );

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'cancelling file picker after settings detail view unmounts does not throw',
    (tester) async {
      final manager = _FakeIconPackManager();
      await pumpSettings(tester, manager);

      await tester.tap(find.text(l10n.s_load_icon_pack));
      await tester.pump();

      tester.view.physicalSize = const Size(600, 800);
      await tester.pump();

      picker.pendingPick!.complete(null);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, isEmpty);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'removing icon pack shows confirmation after settings detail view unmounts',
    (tester) async {
      final removeCompleter = Completer<bool>();
      final manager = _FakeIconPackManager(initialPack: _existingPack)
        ..removeCompleter = removeCompleter;
      await pumpSettings(tester, manager);

      await tester.tap(find.text(l10n.s_remove_icon_pack));
      await tester.pump();
      expect(manager.removeCount, 1);

      tester.view.physicalSize = const Size(600, 800);
      await tester.pump();
      expect(find.text(l10n.s_remove_icon_pack), findsNothing);

      removeCompleter.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(find.text(l10n.l_icon_pack_removed), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'replacing icon pack while mounted keeps replace title during import',
    (tester) async {
      final importCompleter = Completer<bool>();
      final manager = _FakeIconPackManager(initialPack: _existingPack)
        ..importCompleter = importCompleter;
      await pumpSettings(tester, manager);

      await tester.tap(find.text(l10n.s_replace_icon_pack));
      await tester.pump();

      final pickedFile = _PickedFile(Uri.file('/tmp/replacement-icons.zip'));
      picker.pendingPick!.complete(pickedFile);
      await tester.pump();

      expect(find.text(l10n.s_replace_icon_pack), findsOneWidget);
      expect(find.text(l10n.s_loading), findsOneWidget);

      importCompleter.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(find.text(l10n.l_icon_pack_imported), findsOneWidget);
      expect(find.text('Imported pack (2)'), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'IconPackDialog imports picked file after dialog unmounts while file picker is open',
    (tester) async {
      final manager = _FakeIconPackManager();
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      await pumpDialogHost(tester, manager, visible);

      await tester.tap(find.text(l10n.s_load_icon_pack));
      await tester.pump();
      expect(picker.pendingPick, isNotNull);

      visible.value = false;
      await tester.pump();
      expect(find.byType(IconPackDialog), findsNothing);

      final pickedFile = _PickedFile(Uri.file('/tmp/dialog-icons.zip'));
      picker.pendingPick!.complete(pickedFile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, [pickedFile.path]);
      expect(find.text(l10n.l_icon_pack_imported), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'IconPackDialog reports dropped file import failure after dialog unmounts',
    (tester) async {
      final importCompleter = Completer<bool>();
      final manager = _FakeIconPackManager()
        ..importCompleter = importCompleter
        ..errorToSet = 'Corrupt zip';
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      await pumpDialogHost(tester, manager, visible);

      final dropTarget = tester.widget<FileDropTarget>(
        find.byType(FileDropTarget),
      );
      unawaited(dropTarget.onFileDropped(File('/tmp/dropped.zip')));
      await tester.pump();

      visible.value = false;
      await tester.pump();
      expect(find.byType(IconPackDialog), findsNothing);

      importCompleter.complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(manager.importedPaths, ['/tmp/dropped.zip']);
      expect(
        find.text(l10n.l_import_icon_pack_failed('Corrupt zip')),
        findsOneWidget,
      );

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'IconPackDialog removing icon pack shows confirmation after dialog unmounts',
    (tester) async {
      final removeCompleter = Completer<bool>();
      final manager = _FakeIconPackManager(initialPack: _existingPack)
        ..removeCompleter = removeCompleter;
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      await pumpDialogHost(tester, manager, visible);

      await tester.tap(find.byTooltip(l10n.s_remove_icon_pack));
      await tester.pump();
      expect(manager.removeCount, 1);

      visible.value = false;
      await tester.pump();
      expect(find.byType(IconPackDialog), findsNothing);

      removeCompleter.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(find.text(l10n.l_icon_pack_removed), findsOneWidget);

      await flushToast(tester);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );
}
