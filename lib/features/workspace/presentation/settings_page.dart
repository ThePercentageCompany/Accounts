import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/core/offline/offline_outbox.dart';
import 'package:tpc_invoice/core/theme/app_theme.dart';
import 'package:tpc_invoice/core/widgets/app_spacing.dart';
import 'package:tpc_invoice/features/documents/presentation/record_documents_view.dart';
import 'package:tpc_invoice/features/workspace/presentation/backup_settings_panel.dart';
import 'package:tpc_invoice/features/workspace/presentation/sync_settings_panel.dart';
import 'package:tpc_invoice/features/workspace/presentation/system_settings_panel.dart';

/// Workspace Settings: company profile, document designs, preferences and
/// sync, as grouped sections in one centered, scrollable column.
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.api,
    required this.companyId,
    this.employee = false,
    this.outbox,
    this.storageIssue,
    this.onNotifications,
    this.company,
  });
  final SaasApi api;
  final String companyId;
  final bool employee;
  final OfflineOutbox? outbox;
  final String? storageIssue;
  final VoidCallback? onNotifications;

  /// Company profile summary; owners only.
  final Widget? company;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final gutter = AppSpacing.gutter(context);
    final box = outbox;
    final sync = box == null
        ? null
        : SyncSettingsPanel(
            api: api,
            companyId: companyId,
            employee: employee,
            outbox: box,
            storageIssue: storageIssue,
          );
    // The top-bar sync issue icon opens Settings: surface Sync first then.
    return ListenableBuilder(
      listenable: box ?? const AlwaysStoppedAnimation(0),
      builder: (context, _) {
        final urgent = box != null &&
            (box.hasFailed || box.storageError != null || storageIssue != null);
        return _content(context, theme, gutter, sync, urgent);
      },
    );
  }

  Widget _content(BuildContext context, ThemeData theme, double gutter,
      Widget? sync, bool urgent) {
    return ListView(
      key: PageStorageKey((companyId, 'settings-page')),
      padding: EdgeInsets.fromLTRB(gutter, 20, gutter, 32),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Settings',
                    style: theme.textTheme.headlineSmall
                        ?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(
                  employee
                      ? 'Your preferences and the sync status of this device.'
                      : 'Company details, document designs, backups, preferences and sync.',
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 20),
                if (sync != null && urgent) ...[
                  sync,
                  const SizedBox(height: 16),
                ],
                if (company != null) ...[
                  company!,
                  const SizedBox(height: 16),
                ],
                if (!employee) ...[
                  DocumentDesignSettings(api: api, companyId: companyId),
                  const SizedBox(height: 16),
                  BackupSettingsPanel(api: api, companyId: companyId),
                  const SizedBox(height: 16),
                ],
                _PreferencesSection(onNotifications: onNotifications),
                if (sync != null && !urgent) ...[
                  const SizedBox(height: 16),
                  sync,
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Outlined card with an icon header used by every Settings group.
class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.icon,
    required this.title,
    this.description,
    this.trailing,
    this.iconColor,
    required this.children,
  });
  final IconData icon;
  final String title;
  final String? description;
  final Widget? trailing;
  final Color? iconColor;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 12, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: (iconColor ?? scheme.primary).withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, color: iconColor ?? scheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: theme.textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600)),
                      if (description != null) ...[
                        const SizedBox(height: 2),
                        Text(description!,
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant)),
                      ],
                    ],
                  ),
                ),
                if (trailing != null) ...[const SizedBox(width: 8), trailing!],
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outlineVariant),
          ...children,
        ],
      ),
    );
  }
}

class _PreferencesSection extends StatelessWidget {
  const _PreferencesSection({this.onNotifications});
  final VoidCallback? onNotifications;

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 520;
    final appearance = ListenableBuilder(
      listenable: themeController,
      builder: (context, _) => SegmentedButton<ThemeMode>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(
              value: ThemeMode.light,
              icon: Icon(Icons.light_mode_outlined),
              label: Text('Light')),
          ButtonSegment(
              value: ThemeMode.dark,
              icon: Icon(Icons.dark_mode_outlined),
              label: Text('Dark')),
          ButtonSegment(
              value: ThemeMode.system,
              icon: Icon(Icons.brightness_auto_outlined),
              label: Text('System')),
        ],
        selected: {themeController.themeMode},
        onSelectionChanged: (value) =>
            themeController.setThemeMode(value.first),
      ),
    );
    return SettingsSection(
      icon: Icons.tune,
      title: 'Preferences',
      description: 'Saved on this device.',
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Flex(
            direction: narrow ? Axis.vertical : Axis.horizontal,
            crossAxisAlignment:
                narrow ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            children: [
              const _TileText(
                icon: Icons.palette_outlined,
                title: 'Appearance',
                subtitle: 'Light, dark or follow the system theme',
              ),
              if (narrow) const SizedBox(height: 12) else const Spacer(),
              appearance,
            ],
          ),
        ),
        if (onNotifications != null) ...[
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16),
            leading: const Icon(Icons.notifications_outlined),
            title: const Text('Notifications'),
            subtitle: const Text('Enable device push and send a test'),
            trailing: const Icon(Icons.chevron_right),
            onTap: onNotifications,
          ),
        ],
      ],
    );
  }
}

class _TileText extends StatelessWidget {
  const _TileText({
    required this.icon,
    required this.title,
    required this.subtitle,
  });
  final IconData icon;
  final String title, subtitle;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: theme.colorScheme.onSurfaceVariant),
        const SizedBox(width: 16),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: theme.textTheme.bodyLarge),
            Text(subtitle,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ],
        ),
      ],
    );
  }
}

/// Company profile at a glance with edit and branding entry points.
class CompanyProfileSummary extends StatelessWidget {
  const CompanyProfileSummary({
    super.key,
    required this.api,
    required this.companyId,
    required this.record,
    required this.busy,
    this.onEdit,
    this.onBranding,
    this.error,
  });
  final SaasApi api;
  final String companyId;
  final Map<String, dynamic>? record;
  final bool busy;
  final VoidCallback? onEdit, onBranding;

  /// Shown instead of the loading line when the profile could not load.
  final String? error;

  String _value(String key) => '${record?[key] ?? ''}'.trim();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final row = record;
    final pending = row?['_pendingAction'] != null;
    final name = _value('name');
    final logoId = _value('logoDocumentId');
    final subtitle = [
      if (_value('taxNumber').isNotEmpty) 'TRN ${_value('taxNumber')}',
      if (_value('currency').isNotEmpty) _value('currency'),
    ].join(' · ');
    Widget group(String title, List<(String, String)> fields) => SizedBox(
          width: 260,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title.toUpperCase(),
                  style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      letterSpacing: .8,
                      fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              for (final (label, key) in fields)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: scheme.onSurfaceVariant)),
                      Text(
                        _value(key).isEmpty ? 'Not set' : _value(key),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: _value(key).isEmpty ? scheme.outline : null,
                          fontStyle:
                              _value(key).isEmpty ? FontStyle.italic : null,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
    const brandingFields = [
      ('logoDocumentId', 'Logo'),
      ('sealDocumentId', 'Seal'),
      ('managerSignatureDocumentId', 'Manager sign'),
      ('accountantSignatureDocumentId', 'Accountant sign'),
    ];
    return SettingsSection(
      icon: Icons.business_outlined,
      title: 'Company',
      description: 'Shown on invoices, quotations, receipts and payslips.',
      trailing: onEdit == null
          ? null
          : FilledButton.tonalIcon(
              onPressed: busy || pending || row == null ? null : onEdit,
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('Edit'),
            ),
      children: [
        if (row == null)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  error ?? 'Loading company profile…',
                  textAlign: TextAlign.center,
                  style: error == null ? null : TextStyle(color: scheme.error),
                ),
              ),
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Row(
              children: [
                Container(
                  width: 72,
                  height: 72,
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  alignment: Alignment.center,
                  child: logoId.isEmpty
                      ? Text(
                          name.isEmpty ? '?' : name.characters.first,
                          style: theme.textTheme.headlineMedium
                              ?.copyWith(color: scheme.primary),
                        )
                      : PrivateCompanyLogo(
                          key: ValueKey((companyId, logoId)),
                          api: api,
                          companyId: companyId,
                          documentId: logoId,
                          height: 60,
                        ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(name.isEmpty ? 'Company name not set' : name,
                          style: theme.textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700)),
                      if (subtitle.isNotEmpty)
                        Text(subtitle,
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(color: scheme.onSurfaceVariant)),
                      if (pending)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Row(children: [
                            Icon(Icons.cloud_upload_outlined,
                                size: 16, color: scheme.primary),
                            const SizedBox(width: 4),
                            Text('Saving changes…',
                                style: theme.textTheme.labelMedium
                                    ?.copyWith(color: scheme.primary)),
                          ]),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Wrap(
              spacing: 24,
              runSpacing: 12,
              children: [
                group('Contact', const [
                  ('Address', 'address'),
                  ('Email', 'email'),
                  ('Phone', 'phone'),
                ]),
                group('Numbering', const [
                  ('Invoice prefix', 'invoicePrefix'),
                  ('Quotation prefix', 'quotationPrefix'),
                ]),
                group('Bank', const [
                  ('Bank', 'bankName'),
                  ('Account holder', 'accountHolder'),
                  ('Account number', 'accountNumber'),
                  ('IBAN', 'iban'),
                  ('SWIFT', 'swift'),
                ]),
              ],
            ),
          ),
          if (onBranding != null) ...[
            const Divider(height: 1, indent: 16, endIndent: 16),
            InkWell(
              onTap: busy || pending ? null : onBranding,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                child: Row(
                  children: [
                    Icon(Icons.verified_outlined,
                        color: scheme.onSurfaceVariant),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Logo, seal & signatures',
                              style: theme.textTheme.bodyLarge),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final (key, label) in brandingFields)
                                _StatusPill(
                                  label: label,
                                  set: _value(key).isNotEmpty,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right),
                  ],
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, required this.set});
  final String label;
  final bool set;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = set ? scheme.primary : scheme.outline;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: set ? scheme.primaryContainer : null,
        border:
            Border.all(color: set ? Colors.transparent : scheme.outlineVariant),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(set ? Icons.check_circle : Icons.radio_button_unchecked,
              size: 14, color: set ? scheme.onPrimaryContainer : color),
          const SizedBox(width: 4),
          Text(
            set ? label : '$label: not set',
            style: Theme.of(context)
                .textTheme
                .labelSmall
                ?.copyWith(color: set ? scheme.onPrimaryContainer : color),
          ),
        ],
      ),
    );
  }
}
