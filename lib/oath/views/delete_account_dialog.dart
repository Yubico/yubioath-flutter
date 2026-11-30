/*
 * Copyright (C) 2022-2025 Yubico.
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
import 'package:material_symbols_icons/symbols.dart';

import '../../app/message.dart';
import '../../app/models.dart';
import '../../app/state.dart';
import '../../exception/cancellation_exception.dart';
import '../../generated/l10n/app_localizations.dart';
import '../../widgets/basic_dialog.dart';
import '../keys.dart' as keys;
import '../models.dart';
import '../state.dart';

class DeleteAccountDialog extends ConsumerStatefulWidget {
  final DevicePath devicePath;
  final OathCredential credential;
  const DeleteAccountDialog(this.devicePath, this.credential, {super.key});

  @override
  ConsumerState<DeleteAccountDialog> createState() =>
      _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends ConsumerState<DeleteAccountDialog> {
  bool _deleting = false;

  Future<void> _delete() async {
    final l10n = AppLocalizations.of(context);
    final route = ModalRoute.of(context);
    final withContext = ref.read(withContextProvider);
    setState(() => _deleting = true);
    try {
      await ref
          .read(credentialListProvider(widget.devicePath).notifier)
          .deleteAccount(widget.credential);
      await withContext((context) async {
        // The dialog may already have been closed while deleting.
        if (route?.isCurrent ?? false) Navigator.of(context).pop(true);
        showMessage(context, l10n.s_account_deleted);
      });
    } on CancellationException catch (_) {
      // ignored
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return BasicDialog(
      icon: Icon(Symbols.delete),
      title: Text(l10n.q_delete_account),
      actions: [
        TextButton(
          key: keys.deleteButton,
          onPressed: _deleting ? null : _delete,
          child: Text(l10n.s_delete),
        ),
      ],
      content: Column(
        crossAxisAlignment: .start,
        children: [
          Text(
            l10n.p_warning_delete_account,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(fontWeight: .w700),
          ),
          const SizedBox(height: 8.0),
          Text(l10n.p_warning_disable_credential),
        ],
      ),
    );
  }
}
