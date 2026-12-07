import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/core/theme/app_theme.dart';
import 'package:tpc_invoice/core/utils/business_time.dart';

/// Guided restore: verifies the backup, shows exactly what will change,
/// asks the admin to type the company name, applies it and reports back.
/// Pops `true` when the company was restored.
class RestoreBackupDialog extends StatefulWidget {
  const RestoreBackupDialog({
    super.key,
    required this.api,
    required this.companyId,
    required this.companyName,
    required this.timeZone,
    required this.start,
    this.title = 'Restore from backup',
    this.startingLabel = 'Checking the backup…',
  });
  final SaasApi api;
  final String companyId, companyName, timeZone, title, startingLabel;

  /// Starts (or resumes) the restore; resolves to `{restore: {...}}`.
  final Future<Map<String, dynamic>> Function() start;

  static bool confirms(String typed, String companyName) {
    String norm(String v) => v.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
    return typed.trim().isNotEmpty && norm(typed) == norm(companyName);
  }

  @override
  State<RestoreBackupDialog> createState() => _RestoreBackupDialogState();
}

class _RestoreBackupDialogState extends State<RestoreBackupDialog> {
  Map<String, dynamic>? _restore;
  String? _error;
  bool _applying = false;
  Timer? _poll;
  final _confirm = TextEditingController();

  String get _status => '${_restore?['status'] ?? 'STARTING'}';
  String? get _id => _restore?['id'] as String?;

  @override
  void initState() {
    super.initState();
    _confirm.addListener(() => setState(() {}));
    _begin();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _begin() async {
    try {
      _accept(await widget.start());
    } on SaasApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _accept(Map<String, dynamic> result) {
    if (!mounted) return;
    setState(() {
      _restore = (result['restore'] as Map?)?.cast<String, dynamic>();
      if (_status == 'FAILED') _error = '${_restore?['errorMessage'] ?? ''}';
    });
    _poll?.cancel();
    if (['PREPARING', 'APPLYING'].contains(_status)) {
      _poll = Timer(const Duration(seconds: 2), _refresh);
    }
  }

  Future<void> _refresh() async {
    final id = _id;
    if (id == null) return;
    try {
      _accept(await widget.api.restoreStatus(widget.companyId, id));
    } on SaasApiException {
      // Transient: keep polling.
      if (mounted) _poll = Timer(const Duration(seconds: 4), _refresh);
    }
  }

  Future<void> _apply() async {
    final id = _id;
    if (id == null) return;
    setState(() => _applying = true);
    try {
      _accept(await widget.api.applyRestore(widget.companyId, id, _confirm.text));
    } on SaasApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
          content: Text(e.message),
          behavior: SnackBarBehavior.floating,
        ));
      }
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  Future<void> _cancel() async {
    final id = _id;
    _poll?.cancel();
    if (id != null && ['PREPARING', 'READY'].contains(_status)) {
      unawaited(widget.api
          .cancelRestore(widget.companyId, id)
          .catchError((_) => <String, dynamic>{}));
    }
    if (mounted) Navigator.of(context).pop(false);
  }

  String _date(String? iso) {
    final parsed = iso == null ? null : DateTime.tryParse(iso);
    if (parsed == null) return 'an unknown date';
    DateTime local;
    try {
      local = businessTimestamp(parsed.millisecondsSinceEpoch, widget.timeZone);
    } catch (_) {
      local = parsed.toLocal();
    }
    return DateFormat('d MMM yyyy, HH:mm').format(local);
  }

  static String _label(String section) => section
      .replaceAllMapped(RegExp(r'(?<=[a-z])(?=[A-Z])'), (_) => ' ')
      .replaceAll('Products Services', 'Products & services');

  @override
  Widget build(BuildContext context) {
    final busy = ['STARTING', 'PREPARING', 'APPLYING'].contains(_status) &&
        _error == null;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _status != 'APPLYING') {
          _status == 'APPLIED' ? Navigator.of(context).pop(true) : _cancel();
        }
      },
      child: AlertDialog(
        icon: Icon(_icon, color: _iconColor(context), size: 32),
        title: Text(_title),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(child: _body(context)),
        ),
        actions: _actions(context, busy),
      ),
    );
  }

  IconData get _icon => switch (_status) {
        _ when _error != null => Icons.error_outline,
        'APPLIED' => Icons.check_circle,
        'READY' => Icons.settings_backup_restore,
        _ => Icons.hourglass_top,
      };

  Color _iconColor(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_error != null) return scheme.error;
    if (_status == 'APPLIED') {
      return scheme.brightness == Brightness.dark
          ? AppTheme.zohoGreen
          : AppTheme.zohoGreenDark;
    }
    return scheme.primary;
  }

  String get _title => switch (_status) {
        _ when _error != null => 'Restore could not continue',
        'READY' => widget.title,
        'APPLYING' => 'Restoring company…',
        'APPLIED' => 'Company restored',
        _ => widget.title,
      };

  Widget _progress(BuildContext context, String title, String detail) {
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(title, style: theme.textTheme.titleSmall),
      const SizedBox(height: 12),
      const LinearProgressIndicator(),
      const SizedBox(height: 12),
      Text(detail,
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
    ]);
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (_error != null) {
      return Text(_error!.isEmpty ? 'The restore failed. Nothing was changed.' : _error!);
    }
    switch (_status) {
      case 'STARTING':
        return _progress(context, widget.startingLabel,
            'Nothing changes until you review and confirm.');
      case 'PREPARING':
        return _progress(context, 'Checking the backup…',
            'Verifying checksums and comparing every record with your current data. This can take a minute.');
      case 'APPLYING':
        return _progress(context, 'Saving a safety copy, then restoring records…',
            'Keep this window open. Everyone else sees the restored data as their app syncs.');
      case 'APPLIED':
        final totals = ((_restore?['summary'] as Map?)?['totals'] as Map?) ?? {};
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Your company data now matches the backup.',
              style: theme.textTheme.bodyLarge),
          const SizedBox(height: 12),
          _totals(context, totals),
          const SizedBox(height: 12),
          Text(
            'A safety copy of the data from before this restore was saved. '
            'You can undo the restore from Settings → Backups for 30 days.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ]);
    }
    // READY: review what will change.
    final preview = (_restore?['preview'] as Map?) ?? {};
    final backup = (preview['backup'] as Map?) ?? {};
    final totals = (preview['totals'] as Map?) ?? {};
    final sections = ((preview['sections'] as Map?) ?? {})
        .cast<String, dynamic>()
        .entries
        .where((e) => ['updated', 'restored', 'removed']
            .any((k) => ((e.value as Map)[k] ?? 0) > 0))
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final changes = ['updated', 'restored', 'removed']
        .fold<num>(0, (sum, k) => sum + ((totals[k] ?? 0) as num));
    final backupDate = _date(backup['createdAt'] as String?);
    final expires = _restore?['expiresAt'] as String?;

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(children: [
          Icon(Icons.inventory_2_outlined, color: scheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Backup from $backupDate',
                  style: theme.textTheme.bodyLarge
                      ?.copyWith(fontWeight: FontWeight.w600)),
              Text(
                [
                  if (backup['recordCount'] != null)
                    '${NumberFormat.decimalPattern().format(backup['recordCount'])} records',
                  if ((backup['documents'] ?? 0) > 0)
                    '${backup['documents']} documents',
                  'verified',
                ].join(' · '),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 16),
      Text('What will change', style: theme.textTheme.titleSmall),
      const SizedBox(height: 8),
      _totals(context, totals),
      if (sections.isNotEmpty) ...[
        const SizedBox(height: 8),
        Theme(
          data: theme.copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text('Details by section', style: theme.textTheme.bodyMedium),
            children: [
              for (final s in sections)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(children: [
                    Expanded(child: Text(_label(s.key))),
                    Text(
                      [
                        if (((s.value as Map)['updated'] ?? 0) > 0)
                          '${(s.value as Map)['updated']} changed',
                        if (((s.value as Map)['restored'] ?? 0) > 0)
                          '${(s.value as Map)['restored']} brought back',
                        if (((s.value as Map)['removed'] ?? 0) > 0)
                          '${(s.value as Map)['removed']} removed',
                      ].join(' · '),
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ]),
                ),
            ],
          ),
        ),
      ],
      const SizedBox(height: 12),
      if (changes == 0)
        Text('This backup matches your current data. Nothing would change.',
            style: theme.textTheme.bodyMedium)
      else ...[
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.errorContainer.withValues(alpha: .5),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: scheme.error.withValues(alpha: .4)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final line in [
              'Every record returns to how it was on $backupDate. Edits made since then are undone.',
              'Records created after the backup are removed (kept in history, not erased).',
              'Employees not in the backup lose app access. Revoked access is never re-enabled.',
              'A safety copy of today’s data is saved first, so you can undo for 30 days.',
            ])
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6, right: 8),
                    child: Icon(Icons.circle, size: 6, color: scheme.onErrorContainer),
                  ),
                  Expanded(
                    child: Text(line,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: scheme.onErrorContainer)),
                  ),
                ]),
              ),
          ]),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _confirm,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Type “${widget.companyName}” to confirm',
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (_) {
            if (RestoreBackupDialog.confirms(_confirm.text, widget.companyName)) _apply();
          },
        ),
        if (expires != null) ...[
          const SizedBox(height: 6),
          Text('Confirm before ${_date(expires)}.',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant)),
        ],
      ],
    ]);
  }

  Widget _totals(BuildContext context, Map totals) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    Widget chip(String label, Object? n, Color color) {
      final count = (n ?? 0) as num;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: color.withValues(alpha: count > 0 ? .12 : .05),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text('${NumberFormat.decimalPattern().format(count)} $label',
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: count > 0 ? color : scheme.outline,
                fontWeight: FontWeight.w600)),
      );
    }

    return Wrap(spacing: 8, runSpacing: 8, children: [
      chip('changed', totals['updated'],
          dark ? AppTheme.zohoAmber : AppTheme.zohoAmberDark),
      chip('brought back', totals['restored'],
          dark ? AppTheme.zohoGreen : AppTheme.zohoGreenDark),
      chip('removed', totals['removed'], scheme.error),
      chip('unchanged', totals['unchanged'], scheme.outline),
    ]);
  }

  List<Widget> _actions(BuildContext context, bool busy) {
    final scheme = Theme.of(context).colorScheme;
    if (_error != null || _status == 'FAILED' || _status == 'CANCELLED') {
      return [
        FilledButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Close')),
      ];
    }
    if (_status == 'APPLIED') {
      return [
        FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Done')),
      ];
    }
    if (_status == 'APPLYING') return const [];
    final preview = (_restore?['preview'] as Map?) ?? {};
    final totals = (preview['totals'] as Map?) ?? {};
    final changes = ['updated', 'restored', 'removed']
        .fold<num>(0, (sum, k) => sum + ((totals[k] ?? 0) as num));
    return [
      TextButton(onPressed: _applying ? null : _cancel, child: const Text('Cancel')),
      if (_status == 'READY' && changes > 0)
        FilledButton.icon(
          style: FilledButton.styleFrom(
              backgroundColor: scheme.error, foregroundColor: scheme.onError),
          onPressed: !_applying &&
                  RestoreBackupDialog.confirms(_confirm.text, widget.companyName)
              ? _apply
              : null,
          icon: _applying
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: scheme.onError))
              : const Icon(Icons.settings_backup_restore, size: 18),
          label: const Text('Restore company'),
        ),
    ];
  }
}
