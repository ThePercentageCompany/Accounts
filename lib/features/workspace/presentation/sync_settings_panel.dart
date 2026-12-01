import 'sync_change_editor.dart';
import 'package:tpc_invoice/features/workspace/presentation/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/offline/offline_outbox.dart';
import 'package:tpc_invoice/core/widgets/loading.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';

class SyncSettingsPanel extends StatefulWidget {
  const SyncSettingsPanel({
    super.key,
    required this.outbox,
    required this.api,
    required this.companyId,
    this.employee = false,
    this.storageIssue,
  });
  final OfflineOutbox outbox;
  final SaasApi api;
  final String companyId;
  final bool employee;
  final String? storageIssue;
  @override
  State<SyncSettingsPanel> createState() => _SyncSettingsPanelState();
}

class _SyncSettingsPanelState extends State<SyncSettingsPanel> {
  String? _error;
  bool _saving = false;
  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _edit(Map<String, Object?> op) => _run(() async {
        var version = op['expectedVersion'] as int;
        Map<String, dynamic>? serverRecord;
        if (op['action'] != 'create' && op['recordId'] != null) {
          final response = await widget.api.syncBaseline(
            widget.companyId,
            op['table'] as String,
            employee: widget.employee,
          );
          final rows = op['table'] == 'ReportSettings'
              ? [
                  {
                    ...response,
                    'recordId': 'report-settings',
                    'recordVersion': response['version'],
                  },
                ]
              : (response['records'] ?? response['employees']) as List;
          final current =
              rows.where((r) => r['recordId'] == op['recordId']).firstOrNull;
          if (current == null) {
            throw StateError(
              'This record no longer exists online. Discard its rejected edit.',
            );
          }
          version = int.parse('${current['recordVersion']}');
          serverRecord = Map<String, dynamic>.from(current as Map);
        }
        if (!mounted) return;
        final references = <String, List<Map<String, dynamic>>>{};
        final values = Map<String, Object?>.from(op['values'] as Map? ?? {});
        for (final entry in const {
          'customerId': 'Customers',
          'employeeId': 'Employees',
          'shareholderId': 'Shareholders',
          'projectId': 'Projects',
          'invoiceId': 'Invoices',
        }.entries) {
          if (!values.containsKey(entry.key)) continue;
          try {
            final response = entry.value == 'Employees' && !widget.employee
                ? await widget.api.employees(widget.companyId)
                : await widget.api.records(
                    widget.companyId,
                    entry.value,
                    employee: widget.employee,
                  );
            references[entry.key] =
                ((response['records'] ?? response['employees']) as List)
                    .map((r) => Map<String, dynamic>.from(r as Map))
                    .toList();
          } catch (_) {
            /* Keep saved references if unavailable. */
          }
        }
        if (!mounted) return;
        final corrected = await showDialog<Map<String, Object?>>(
          context: context,
          builder: (_) => SyncChangeEditor(
            section: '${op['table']}',
            serverValues: serverRecord,
            references: references,
            values: Map<String, Object?>.from(op['values'] as Map? ?? {}),
          ),
        );
        if (corrected != null && mounted) {
          await widget.outbox.correctRejected(
            op['operationId'] as String,
            corrected,
            expectedVersion: version,
          );
        }
      });

  Future<void> _delete(Map<String, Object?> op) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard rejected local change?'),
        content: const Text(
          'This change was rejected by the server. Its local edit will be removed. Dependent changes that have not been submitted will also be discarded.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (yes == true && mounted) {
      await _run(
        () => widget.outbox.discardRejected(
          operationId: op['operationId'] as String,
        ),
      );
    }
  }

  static String _humanize(Object? value) => '$value'
      .replaceAllMapped(RegExp(r'(?<=[a-z])([A-Z])'), (m) => ' ${m[1]}')
      .toLowerCase()
      .replaceFirstMapped(RegExp(r'^.'), (m) => m[0]!.toUpperCase());

  Widget _notice(BuildContext context, IconData icon, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: scheme.onErrorContainer, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Text(text, style: TextStyle(color: scheme.onErrorContainer)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.outbox,
        builder: (context, _) {
          final box = widget.outbox;
          final theme = Theme.of(context);
          final scheme = theme.colorScheme;
          final issues = box.pending
              .where((op) => op['error'] != null || op['state'] == 'failed')
              .toList();
          final storage = box.storageError ?? widget.storageIssue;
          final failed = box.hasFailed || storage != null;
          final (IconData icon, Color color, String headline) = failed
              ? (Icons.sync_problem, scheme.error, 'Needs attention')
              : box.syncing
                  ? (Icons.sync, scheme.primary, 'Syncing…')
                  : box.pending.isNotEmpty
                      ? (
                          Icons.cloud_queue,
                          scheme.tertiary,
                          '${box.pending.length} change${box.pending.length == 1 ? '' : 's'} waiting to sync',
                        )
                      : (
                          Icons.cloud_done_outlined,
                          scheme.primary,
                          'All changes synced'
                        );
          return SettingsSection(
            icon: icon,
            iconColor: color,
            title: 'Sync & device storage',
            description:
                'Changes are saved on this device first and sync in the background. Reports and document numbers are confirmed by the server.',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(headline,
                              style: theme.textTheme.titleSmall?.copyWith(
                                  color: color, fontWeight: FontWeight.w600)),
                          Text(
                            '${box.status} · ${box.pending.length} awaiting confirmation',
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: box.syncing || _saving
                          ? null
                          : () {
                              box.retry().ignore();
                            },
                      icon: box.syncing
                          ? const AppActivityIndicator(radius: 8)
                          : const Icon(Icons.sync, size: 18),
                      label: const Text('Retry sync'),
                    ),
                  ],
                ),
              ),
              if (storage != null)
                _notice(context, Icons.sd_card_alert_outlined, '$storage'),
              if (_error != null)
                _notice(context, Icons.error_outline, _error!),
              if (issues.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Row(
                    children: [
                      Icon(Icons.check_circle_outline,
                          size: 18, color: scheme.primary),
                      const SizedBox(width: 8),
                      Text('No sync errors.',
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: scheme.onSurfaceVariant)),
                    ],
                  ),
                )
              else
                const SizedBox(height: 12),
              for (final op in issues)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  padding: const EdgeInsets.fromLTRB(12, 12, 8, 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: op['state'] == 'failed'
                          ? scheme.error.withValues(alpha: .5)
                          : scheme.outlineVariant,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            op['state'] == 'failed'
                                ? Icons.error_outline
                                : Icons.hourglass_top,
                            size: 18,
                            color: op['state'] == 'failed'
                                ? scheme.error
                                : scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${_humanize(op['table'])} · ${_humanize(op['action'])}',
                              style: theme.textTheme.titleSmall,
                            ),
                          ),
                          Text(box.operationStatus(op),
                              style: theme.textTheme.labelSmall
                                  ?.copyWith(color: scheme.onSurfaceVariant)),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text('${op['error']}', style: theme.textTheme.bodySmall),
                      Wrap(
                        spacing: 8,
                        children: [
                          if (op['errorCode'] != 'VERSION_CONFLICT')
                            TextButton(
                              onPressed: _saving || box.syncing
                                  ? null
                                  : () {
                                      if (op['state'] == 'failed') {
                                        _run(
                                          () => box.correctRejected(
                                            op['operationId'] as String,
                                            Map<String, Object?>.from(
                                              op['values'] as Map? ?? {},
                                            ),
                                            expectedVersion:
                                                op['expectedVersion'] as int,
                                          ),
                                        );
                                      } else {
                                        box.retry().ignore();
                                      }
                                    },
                              child: const Text('Retry'),
                            ),
                          if (op['state'] == 'failed') ...[
                            TextButton(
                              onPressed: _saving ? null : () => _edit(op),
                              child: const Text('Edit'),
                            ),
                            TextButton(
                              onPressed: _saving ? null : () => _delete(op),
                              child: const Text('Discard'),
                            ),
                          ] else
                            const Padding(
                              padding: EdgeInsets.all(8),
                              child: Text(
                                'Awaiting confirmation; retained for a safe retry.',
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      );
}
