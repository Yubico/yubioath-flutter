/*
 * Copyright (C) 2024-2025 Yubico.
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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../app/logging.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../desktop/models.dart';
import '../../desktop/state.dart';
import '../../exception/cancellation_exception.dart';
import '../../exception/ctap_exception.dart';
import '../../fido/models.dart';
import '../../fido/state.dart';
import '../../generated/l10n/app_localizations.dart';
import '../../management/models.dart';
import '../../management/state.dart';
import '../../oath/state.dart';
import '../../piv/keys.dart';
import '../../piv/state.dart';
import '../../widgets/responsive_dialog.dart';
import '../features.dart' as features;
import '../message.dart';
import '../models.dart';
import '../state.dart';
import 'elevate_fido_buttons.dart';
import 'keys.dart';

final _log = Logger('fido.views.reset_dialog');

extension on Capability {
  IconData get _icon => switch (this) {
    Capability.oath => Symbols.supervisor_account,
    Capability.fido2 => Symbols.passkey,
    Capability.piv => Symbols.id_card,
    _ => throw UnsupportedError('Icon not defined'),
  };
}

List<Capability> getResetCapabilities(FeatureProvider hasFeature) => [
  if (hasFeature(features.oath)) Capability.oath,
  if (hasFeature(features.fido)) Capability.fido2,
  if (hasFeature(features.piv)) Capability.piv,
];

bool requiresGlobalReset(YubiKeyData data) {
  final enabled =
      data.info.config.enabledCapabilities[data.node.transport] ?? 0;
  final isBio = [
    FormFactor.usbABio,
    FormFactor.usbCBio,
  ].contains(data.info.formFactor);
  return isBio && (enabled & Capability.piv.value) != 0;
}

class ResetDialog extends ConsumerStatefulWidget {
  final YubiKeyData data;
  final Capability? application;

  const ResetDialog(this.data, {super.key, this.application});

  @override
  ConsumerState<ConsumerStatefulWidget> createState() => _ResetDialogState();
}

class _ResetDialogState extends ConsumerState<ResetDialog> {
  late Capability? _application;
  late bool _globalReset;
  late bool _longTouch;

  // If true, FIDO reset is disabled for the current transport.
  bool _fidoTransportDisabled = false;
  StreamSubscription<InteractionEvent>? _subscription;
  InteractionEvent? _interaction;
  int _currentStep = -1;
  bool _resetting = false;
  late final int _totalSteps;

  @override
  void initState() {
    super.initState();
    final nfc = widget.data.node.transport == Transport.nfc;
    _totalSteps = nfc ? 2 : 4;
    _globalReset = requiresGlobalReset(widget.data);
    _application = !_globalReset ? widget.application : null;

    // on Android & USB we have to query the FIDO reset parameters
    if (isAndroid && !nfc) {
      Future.microtask(() {
        MethodChannel(
          'android.fido.methods',
        ).invokeMethod('getFidoResetProperties').then((response) {
          try {
            final fidoResetProperties = jsonDecode(response);
            if (fidoResetProperties['success'] == true) {
              setState(() {
                _updateResetParameters(
                  fidoResetProperties['long_touch_for_reset'],
                  fidoResetProperties['transports_for_reset'],
                );
              });
            }
          } catch (e) {
            _log.error('Failed to get FIDO reset properties');
          }
        });
      });
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  String _getMessage() {
    final l10n = AppLocalizations.of(context);
    final nfc = widget.data.node.transport == Transport.nfc;
    if (_currentStep == _totalSteps) {
      return l10n.l_fido_app_reset;
    }
    return switch (_interaction) {
      InteractionEvent.remove =>
        nfc ? l10n.l_remove_yk_from_reader : l10n.l_unplug_yk,
      InteractionEvent.insert =>
        nfc ? l10n.l_replace_yk_on_reader : l10n.l_reinsert_yk,
      InteractionEvent.touch =>
        _longTouch ? l10n.l_long_touch_button_now : l10n.l_touch_button_now,
      InteractionEvent.wait => l10n.s_please_wait,
      null => '',
    };
  }

  void _updateResetParameters(
    bool longTouchForReset,
    List<dynamic> transportsForReset,
  ) {
    _longTouch = longTouchForReset;

    _fidoTransportDisabled =
        transportsForReset.isNotEmpty &&
        !transportsForReset.contains(widget.data.node.transport.name);
  }

  @override
  Widget build(BuildContext context) {
    final hasFeature = ref.watch(featureProvider);
    final supported =
        widget.data.info.supportedCapabilities[widget.data.node.transport] ?? 0;

    final theme = Theme.of(context);
    final textTheme = theme.textTheme;
    final colorScheme = theme.colorScheme;

    final l10n = AppLocalizations.of(context);
    final usbTransport = widget.data.node.transport == Transport.usb;

    double progress = _currentStep == -1 ? 0.0 : _currentStep / _totalSteps;
    final winNonElevated =
        Platform.isWindows &&
        !ref.watch(rpcStateProvider.select((state) => state.isAdmin));
    final needsElevation = winNonElevated && _application == Capability.fido2;

    // show the progress widgets on desktop, or on Android when using USB
    final showResetProgress =
        _resetting && (!Platform.isAndroid || usbTransport);

    if (widget.data.info.config.enabledCapabilities[widget
                    .data
                    .node
                    .transport]! &
                Capability.fido2.value !=
            0 &&
        !winNonElevated) {
      if (isDesktop) {
        // on desktop we have direct access to the ctap info
        final ctapInfo =
            ref.watch(fidoStateProvider(widget.data.node.path)).value?.info ??
            {};

        _updateResetParameters(
          ctapInfo['long_touch_for_reset'] == true,
          ctapInfo['transports_for_reset'] as List? ?? [],
        );
      }
    }

    return ResponsiveDialog(
      title: Text(l10n.s_factory_reset),
      key: factoryResetCancel,
      allowCancel: !_resetting || _application == Capability.fido2,
      onCancel: switch (_application) {
        Capability.fido2 =>
          _currentStep < _totalSteps
              ? () {
                  _currentStep = -1;
                  _subscription?.cancel();
                  if (isAndroid) {
                    _resetSection();
                  }
                }
              : null,
        _ =>
          isAndroid && _application != null
              ? () {
                  _resetSection();
                }
              : null,
      },
      actions: [
        if (_currentStep < _totalSteps)
          TextButton(
            onPressed: !_resetting
                ? switch (_application) {
                    Capability.fido2 =>
                      !_fidoTransportDisabled
                          ? () async {
                              _subscription = ref
                                  .read(
                                    fidoStateProvider(
                                      widget.data.node.path,
                                    ).notifier,
                                  )
                                  .reset()
                                  .listen(
                                    (event) {
                                      setState(() {
                                        _resetting = true;
                                        _currentStep++;
                                        _interaction = event;
                                      });
                                    },
                                    onDone: () async {
                                      setState(() {
                                        _currentStep = _totalSteps;
                                      });
                                      _subscription = null;
                                      if (isAndroid && !usbTransport) {
                                        // close the dialog after reset over NFC on Android
                                        await ref.read(withContextProvider)((
                                          context,
                                        ) async {
                                          Navigator.of(context).pop();
                                          showMessage(
                                            context,
                                            l10n.l_fido_app_reset,
                                          );
                                        });
                                      }
                                    },
                                    onError: (e) {
                                      if (e is CancellationException) {
                                        setState(() {
                                          _resetting = false;
                                          _currentStep = -1;
                                          _application = null;
                                        });
                                        return;
                                      }

                                      _log.error(
                                        'Error performing FIDO reset',
                                        e,
                                      );

                                      if (!context.mounted) return;
                                      Navigator.of(context).pop();
                                      final String errorMessage;
                                      // TODO: Make this cleaner than importing desktop specific RpcError.
                                      if (e is RpcError) {
                                        if (e.status == 'connection-error') {
                                          errorMessage =
                                              l10n.l_failed_connecting_to_fido;
                                        } else if (e.status == 'key-mismatch') {
                                          errorMessage =
                                              l10n.l_wrong_inserted_yk_error;
                                        } else if (e.status ==
                                            'user-action-timeout') {
                                          errorMessage =
                                              l10n.l_user_action_timeout_error;
                                        } else {
                                          errorMessage = e.message;
                                        }
                                      } else if (e is CtapException &&
                                          e.error == 0x30) {
                                        // NOT_ALLOWED
                                        errorMessage = l10n
                                            .l_reset_not_allowed_over(
                                              widget.data.node.transport
                                                  .getDisplayName(l10n),
                                            );
                                      } else {
                                        errorMessage = e.toString();
                                      }
                                      showMessage(
                                        context,
                                        l10n.l_reset_failed(errorMessage),
                                        duration: const Duration(seconds: 4),
                                      );
                                    },
                                  );
                            }
                          : null,
                    Capability.oath => () async {
                      setState(() {
                        _resetting = true;
                      });
                      try {
                        await ref
                            .read(
                              oathStateProvider(widget.data.node.path).notifier,
                            )
                            .reset();
                        await ref.read(withContextProvider)((context) async {
                          Navigator.of(context).pop();
                          showMessage(context, l10n.l_oath_application_reset);
                        });
                      } catch (e) {
                        if (e is CancellationException) {
                          setState(() {
                            _resetting = false;
                            _currentStep = -1;
                            _application = null;
                          });
                          return;
                        }
                      }
                    },
                    Capability.piv => () async {
                      setState(() {
                        _resetting = true;
                      });
                      try {
                        await ref
                            .read(
                              pivStateProvider(widget.data.node.path).notifier,
                            )
                            .reset();
                      } on Exception catch (error) {
                        if (!isIOS) rethrow;
                        if (!context.mounted) return;
                        setState(() => _resetting = false);
                        if (error is! CancellationException) {
                          showExceptionMessage(context, error);
                        }
                        return;
                      }

                      // Show dismissed banner upon reset
                      ref
                          .read(
                            dismissedBannersProvider(
                              widget.data.info.serial,
                            ).notifier,
                          )
                          .showBanner(pivPinDefaultBannerKey);

                      await ref.read(withContextProvider)((context) async {
                        Navigator.of(context).pop();
                        showMessage(context, l10n.l_piv_app_reset);
                      });
                    },
                    null =>
                      _globalReset
                          ? () async {
                              setState(() {
                                _resetting = true;
                              });
                              final route = ModalRoute.of(context);
                              try {
                                await ref
                                    .read(
                                      managementStateProvider(
                                        widget.data.node.path,
                                      ).notifier,
                                    )
                                    .deviceReset();
                              } on PlatformException catch (error) {
                                if (!isIOS) rethrow;
                                if (!context.mounted) return;
                                setState(() => _resetting = false);
                                if (error.code == 'cancelled') return;
                                showExceptionMessage(context, error);
                                return;
                              }
                              await ref.read(withContextProvider)((
                                context,
                              ) async {
                                if (route?.isCurrent ?? false) {
                                  Navigator.of(context).pop();
                                }
                                showMessage(context, l10n.s_factory_reset);
                              });
                            }
                          : null,
                    _ => throw UnsupportedError('Application cannot be reset'),
                  }
                : null,
            key: factoryResetReset,
            child: Text(l10n.s_reset),
          ),
      ],
      builder: (context, _) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18.0),
        child: Column(
          crossAxisAlignment: .start,
          children:
              [
                    if (!_globalReset)
                      Builder(
                        builder: (context) {
                          final width = MediaQuery.of(context).size.width;
                          final showLabels = width > 320;
                          final enabled =
                              widget.data.info.config.enabledCapabilities[widget
                                  .data
                                  .node
                                  .transport] ??
                              0;
                          return SegmentedButton<Capability>(
                            emptySelectionAllowed: true,
                            segments: getResetCapabilities(hasFeature)
                                .where((c) => supported & c.value != 0)
                                .map(
                                  (c) => ButtonSegment(
                                    value: c,
                                    icon: Icon(
                                      c._icon,
                                      key: switch (c) {
                                        Capability.oath =>
                                          factoryResetPickResetOath,
                                        Capability.fido2 =>
                                          factoryResetPickResetFido2,
                                        Capability.piv =>
                                          factoryResetPickResetPiv,
                                        _ => const Key('_invalid'), // no reset
                                      },
                                    ),
                                    label: showLabels
                                        ? Text(c.getDisplayName(l10n))
                                        : null,
                                    tooltip: !showLabels
                                        ? c.getDisplayName(l10n)
                                        : null,
                                    enabled:
                                        enabled & c.value != 0 &&
                                        (_currentStep == -1),
                                  ),
                                )
                                .toList(),
                            selected: _application != null
                                ? {_application!}
                                : {},
                            onSelectionChanged: (selected) {
                              setState(() {
                                _application = selected.first;
                              });
                            },
                          );
                        },
                      ),
                    Text(
                      switch (_application) {
                        Capability.oath => l10n.p_warning_factory_reset,
                        Capability.piv => l10n.p_warning_piv_reset,
                        Capability.fido2 => l10n.p_warning_deletes_accounts,
                        _ =>
                          _globalReset
                              ? l10n.p_warning_global_reset
                              : l10n.p_factory_reset_an_app,
                      },
                      style: Theme.of(
                        context,
                      ).textTheme.bodyMedium?.copyWith(fontWeight: .w700),
                    ),
                    if (needsElevation) ...[
                      Text(l10n.p_elevated_permissions_required),
                      const ElevateFidoButtons(),
                    ] else ...[
                      Text(switch (_application) {
                        Capability.oath => l10n.p_warning_disable_credentials,

                        Capability.piv => l10n.p_warning_piv_reset_desc,
                        Capability.fido2 => l10n.p_warning_disable_accounts,
                        _ =>
                          _globalReset
                              ? l10n.p_warning_global_reset_desc
                              : l10n.p_factory_reset_desc,
                      }),
                    ],
                    if (_application == Capability.fido2 &&
                        _fidoTransportDisabled)
                      Row(
                        children: [
                          Icon(
                            Symbols.warning_amber,
                            size: 14.0,
                            color: colorScheme.tertiary,
                          ),
                          const SizedBox(width: 8.0),
                          Flexible(
                            child: Text(
                              l10n.l_reset_not_allowed_over(
                                widget.data.node.transport.getDisplayName(l10n),
                              ),
                              style: textTheme.bodyMedium?.copyWith(
                                color: colorScheme.tertiary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    if (showResetProgress)
                      if (_application == Capability.fido2 &&
                          _currentStep >= 0) ...[
                        Text('${l10n.s_status}: ${_getMessage()}'),
                        LinearProgressIndicator(value: progress),
                      ] else
                        const LinearProgressIndicator(),
                  ]
                  .map(
                    (e) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8.0),
                      child: e,
                    ),
                  )
                  .toList(),
        ),
      ),
    );
  }

  void _resetSection() {
    ref.read(currentSectionProvider.notifier).setCurrentSection(Section.home);
  }
}
