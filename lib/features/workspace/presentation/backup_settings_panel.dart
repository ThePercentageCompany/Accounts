import 'dart:async';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/core/theme/app_theme.dart';
import 'package:tpc_invoice/core/utils/business_time.dart';
import 'package:tpc_invoice/core/utils/file_download.dart';
import 'package:tpc_invoice/features/workspace/presentation/drive_link_dialog.dart';
import 'package:tpc_invoice/features/workspace/presentation/restore_backup_dialog.dart';
import 'package:tpc_invoice/features/workspace/presentation/settings_page.dart';

/// Admin Settings → Backups: monthly company backups to Google Drive, an
/// on-demand Drive backup, a local ZIP download and the recent history.
class BackupSettingsPanel extends StatefulWidget {
  const BackupSettingsPanel({
    super.key,
    required this.api,
    required this.companyId,
  });
  final SaasApi api;
  final String companyId;

  @override
  State<BackupSettingsPanel> createState() => _BackupSettingsPanelState();
}

class _BackupSettingsPanelState extends State<BackupSettingsPanel> {
  static const _retention = [3, 6, 12, 24, 36, 0];

  Map<String, dynamic>? _view;
  String? _loadError;

  /// Unsaved schedule edits; null when the form matches the server.
  Map<String, Object?>? _draft;
  String? _busy; // 'save' | 'connect' | 'disconnect' | 'run' | 'download'
  bool _awaitingGoogle = false;
  String? _connectedBefore;
  Timer? _poll;
  DateTime? _pollUntil;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // Returning from the Google consent browser tab or app refreshes status.
    _lifecycle = AppLifecycleListener(onResume: () {
      if (_awaitingGoogle) _load(quiet: true);
    });
    _load();
  }

  @override
  void didUpdateWidget(BackupSettingsPanel old) {
    super.didUpdateWidget(old);
    if (old.companyId != widget.companyId) {
      _stopPolling();
      setState(() {
        _view = null;
        _draft = null;
        _awaitingGoogle = false;
      });
      _load();
    }
  }

  @override
  void dispose() {
    _stopPolling();
    _lifecycle.dispose();
    super.dispose();
  }

  Map<String, dynamic> get _settings =>
      (_view?['settings'] as Map?)?.cast<String, dynamic>() ?? const {};
  Map<String, dynamic> get _connection =>
      (_view?['connection'] as Map?)?.cast<String, dynamic>() ?? const {};
  List<Map<String, dynamic>> get _runs => ((_view?['runs'] as List?) ?? const [])
      .whereType<Map>()
      .map((r) => r.cast<String, dynamic>())
      .toList();
  bool get _connected => _connection['connected'] == true;
  bool get _needsReconnect => _connection['status'] == 'RECONNECT_REQUIRED';
  bool get _running => _runs.any((r) => r['status'] == 'RUNNING');
  String get _timeZone => '${_view?['timeZone'] ?? 'Asia/Dubai'}';
  Object? _value(String key) => (_draft ?? _settings)[key];

  Future<void> _load({bool quiet = false}) async {
    try {
      final view = await widget.api.driveBackup(widget.companyId);
      if (!mounted) return;
      final wasRunning = _view != null && _running;
      setState(() {
        _view = view;
        if (wasRunning && !_running) {
          final latest = _runs.firstOrNull;
          if (latest?['status'] == 'SUCCEEDED') {
            _toast('Backup saved to Google Drive.');
          } else if (latest?['status'] == 'FAILED') {
            _toast('${latest?['errorMessage'] ?? 'The backup failed.'}',
                error: true);
          }
        }
        _loadError = null;
        final connection = (view['connection'] as Map?) ?? const {};
        if (_awaitingGoogle &&
            connection['connected'] == true &&
            '${connection['connectedAt']}' != _connectedBefore) {
          _awaitingGoogle = false;
          _toast('Google Drive connected. Monthly backups are on.');
        }
      });
      _schedulePolling();
    } on SaasApiException catch (e) {
      if (!mounted) return;
      if (quiet && _view != null) return;
      setState(() => _loadError = e.message);
    }
  }

  /// Polls while a backup runs or a Google consent tab is open.
  void _schedulePolling() {
    final needed = _running || _awaitingGoogle;
    if (!needed) return _stopPolling();
    _pollUntil ??= DateTime.now().add(const Duration(minutes: 10));
    if (DateTime.now().isAfter(_pollUntil!)) {
      _stopPolling();
      if (_awaitingGoogle && mounted) setState(() => _awaitingGoogle = false);
      return;
    }
    _poll ??= Timer.periodic(
      Duration(seconds: _awaitingGoogle ? 3 : 4),
      (_) => _load(quiet: true),
    );
  }

  void _stopPolling() {
    _poll?.cancel();
    _poll = null;
    _pollUntil = null;
  }

  void _toast(String message, {bool error = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? Theme.of(context).colorScheme.error : null,
      behavior: SnackBarBehavior.floating,
    ));
  }

  Future<void> _act(String name, Future<void> Function() action) async {
    if (_busy != null) return;
    setState(() => _busy = name);
    try {
      await action();
    } on SaasApiException catch (e) {
      if (mounted) _toast(e.message, error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _edit(String key, Object? value) => setState(() {
        final next = {...(_draft ?? _settings), key: value};
        final same = next.entries.every((e) => _settings[e.key] == e.value);
        _draft = same ? null : next;
      });

  Future<void> _save() => _act('save', () async {
        final view = await widget.api.saveDriveBackup(widget.companyId, {
          for (final key in const [
            'enabled',
            'dayOfMonth',
            'hour',
            'retention',
            'includeDocuments'
          ])
            key: _draft![key],
        });
        if (!mounted) return;
        setState(() {
          _view = view;
          _draft = null;
        });
        _toast('Backup schedule saved.');
      });

  Future<void> _connect() => _act('connect', () async {
        final url = await widget.api.connectDriveBackup(widget.companyId);
        final opened = await launchUrl(Uri.parse(url),
            mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank');
        if (!mounted) return;
        if (!opened) {
          _toast('Could not open Google sign-in. Allow pop-ups and try again.',
              error: true);
          return;
        }
        setState(() {
          _awaitingGoogle = true;
          _connectedBefore = '${_connection['connectedAt']}';
          _pollUntil = null;
        });
        _schedulePolling();
      });

  Future<void> _connectLink() async {
    if (_busy != null) return;
    _stopPolling();
    setState(() => _awaitingGoogle = false);
    final view = await showDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          DriveLinkDialog(api: widget.api, companyId: widget.companyId),
    );
    if (view == null || !mounted) return;
    setState(() {
      _view = view;
      _draft = null;
    });
    _toast('Google Drive connected with a link. Monthly backups are on.');
  }

  /// Reconnects the way the company connected before.
  void _reconnect() => _connection['provider'] == 'SCRIPT' ? _connectLink() : _connect();

  Future<void> _disconnect() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.link_off),
        title: const Text('Disconnect Google Drive?'),
        content: Text(
            'Monthly backups stop and TPC Accounts loses access to the backup folder. '
            'Backups already in your Drive are kept.'
            '${_connection['provider'] == 'SCRIPT' ? '\n\nTo remove the link completely, also delete the backup script at script.google.com.' : ''}'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Disconnect')),
        ],
      ),
    );
    if (confirmed != true) return;
    await _act('disconnect', () async {
      final view = await widget.api.disconnectDriveBackup(widget.companyId);
      if (!mounted) return;
      setState(() {
        _view = view;
        _draft = null;
      });
      _toast('Google Drive disconnected.');
    });
  }

  Future<void> _runNow() => _act('run', () async {
        final view = await widget.api.runDriveBackup(widget.companyId);
        if (!mounted) return;
        setState(() => _view = view);
        _toast('Backup started. It appears in your Drive in a minute or two.');
        _pollUntil = null;
        _schedulePolling();
      });

  Future<void> _download() => _act('download', () async {
        final bytes = await widget.api.downloadBackup(widget.companyId);
        final stamp = DateFormat('yyyy-MM-dd_HHmm').format(DateTime.now());
        await downloadFile(bytes,
            filename: 'TPC-Backup_$stamp.zip', mimeType: 'application/zip');
        if (mounted) _toast('Backup downloaded.');
      });

  /// Opens the guided restore dialog; on success every cached read is
  /// refreshed so this device shows the restored data straight away.
  Future<void> _restore(Future<Map<String, dynamic>> Function() start,
      {String title = 'Restore from backup',
      String startingLabel = 'Checking the backup…'}) async {
    if (_busy != null) return;
    final restored = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RestoreBackupDialog(
        api: widget.api,
        companyId: widget.companyId,
        companyName: '${_view?['companyName'] ?? ''}',
        timeZone: _timeZone,
        title: title,
        startingLabel: startingLabel,
        start: start,
      ),
    );
    if (!mounted) return;
    if (restored == true) {
      widget.api.cache.invalidate((_) => true);
      _toast('Company restored. Undo is available here for 30 days.');
    }
    await _load(quiet: true);
  }

  void _restoreRun(Map<String, dynamic> run) => _restore(
        () => widget.api.startRestore(
            widget.companyId, {'source': 'DRIVE', 'runId': run['id']}),
        startingLabel: 'Downloading the backup from Google Drive…',
      );

  Future<void> _restoreFile() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
      withData: true,
    );
    final bytes = picked?.files.single.bytes;
    if (picked == null || !mounted) return;
    if (bytes == null) {
      _toast('Could not read that file. Try again.', error: true);
      return;
    }
    await _restore(() => widget.api.uploadRestore(widget.companyId, bytes),
        startingLabel: 'Uploading ${picked.files.single.name}…');
  }

  void _undoRestore(Map last) => _restore(
        () => widget.api.startRestore(
            widget.companyId, {'source': 'SAFETY', 'restoreId': last['id']}),
        title: 'Undo restore',
        startingLabel: 'Loading the safety copy…',
      );

  Future<void> _open(String? url) async {
    if (url == null) return;
    if (!await launchUrl(Uri.parse(url),
        mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank')) {
      if (mounted) _toast('Could not open Google Drive.', error: true);
    }
  }

  String _time(String? iso, {bool withYear = true}) {
    final parsed = iso == null ? null : DateTime.tryParse(iso);
    if (parsed == null) return '';
    DateTime local;
    try {
      local = businessTimestamp(parsed.millisecondsSinceEpoch, _timeZone);
    } catch (_) {
      local = parsed.toLocal();
    }
    return DateFormat(withYear ? 'd MMM yyyy, HH:mm' : 'd MMM, HH:mm')
        .format(local);
  }

  static String _ordinal(int n) {
    if (n >= 11 && n <= 13) return '${n}th';
    return '$n${switch (n % 10) {
      1 => 'st',
      2 => 'nd',
      3 => 'rd',
      _ => 'th'
    }}';
  }

  static String _size(num? bytes) {
    if (bytes == null) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  ({String label, Color color, IconData icon}) _badge(ColorScheme scheme) {
    final dark = scheme.brightness == Brightness.dark;
    if (!_connected) {
      return (
        label: 'Not set up',
        color: scheme.outline,
        icon: Icons.cloud_off_outlined
      );
    }
    if (_needsReconnect || _runs.firstOrNull?['status'] == 'FAILED') {
      return (
        label: 'Needs attention',
        color: dark ? AppTheme.zohoAmber : AppTheme.zohoAmberDark,
        icon: Icons.warning_amber_rounded
      );
    }
    if (_settings['enabled'] != true) {
      return (
        label: 'Paused',
        color: scheme.outline,
        icon: Icons.pause_circle_outline
      );
    }
    return (
      label: 'Active',
      color: dark ? AppTheme.zohoGreen : AppTheme.zohoGreenDark,
      icon: Icons.check_circle
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final view = _view;
    Widget? trailing;
    if (view != null) {
      final badge = _badge(scheme);
      trailing = Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: badge.color.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(badge.icon, size: 16, color: badge.color),
          const SizedBox(width: 4),
          Text(badge.label,
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: badge.color, fontWeight: FontWeight.w600)),
        ]),
      );
    }
    return SettingsSection(
      icon: Icons.backup_outlined,
      title: 'Backups',
      description:
          'Monthly copies of all company data, saved to your Google Drive.',
      trailing: trailing,
      children: view == null
          ? [
              Padding(
                padding: const EdgeInsets.all(24),
                child: _loadError == null
                    ? const Center(child: CircularProgressIndicator())
                    : Column(children: [
                        Text(_loadError!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: scheme.error)),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () {
                            setState(() => _loadError = null);
                            _load();
                          },
                          icon: const Icon(Icons.refresh),
                          label: const Text('Retry'),
                        ),
                      ]),
              ),
            ]
          : [
              if (_view?['activeRestore'] != null ||
                  _view?['lastRestore'] != null)
                _restoreBlock(theme),
              _connectionBlock(theme),
              if (_connected) ...[
                const Divider(height: 1),
                _scheduleBlock(theme),
              ],
              const Divider(height: 1),
              _actionsBlock(theme),
              if (_runs.isNotEmpty) ...[
                const Divider(height: 1),
                _historyBlock(theme),
              ],
            ],
    );
  }

  Widget _notice(ThemeData theme,
      {required IconData icon,
      required String text,
      required Color color,
      Widget? action}) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: .35)),
      ),
      child: Row(children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
        if (action != null) ...[const SizedBox(width: 8), action],
      ]),
    );
  }

  /// A restore awaiting review/finishing, or the latest undoable restore.
  Widget _restoreBlock(ThemeData theme) {
    final scheme = theme.colorScheme;
    final active = (_view?['activeRestore'] as Map?)?.cast<String, dynamic>();
    final last = (_view?['lastRestore'] as Map?)?.cast<String, dynamic>();
    final Widget notice;
    if (active != null) {
      final applying = active['status'] == 'APPLYING';
      notice = _notice(theme,
          icon: applying ? Icons.sync : Icons.pending_actions_outlined,
          color: scheme.primary,
          text: applying
              ? 'A restore is being applied to this company.'
              : 'A restore is waiting for your review.',
          action: TextButton(
            onPressed: _busy == null
                ? () => _restore(() async => {
                      'restore': await widget.api
                          .restoreStatus(widget.companyId, active['id'] as String)
                          .then((r) => r['restore'])
                    })
                : null,
            child: Text(applying ? 'View' : 'Review'),
          ));
    } else {
      notice = _notice(theme,
          icon: Icons.history,
          color: scheme.primary,
          text:
              'Restored to the backup from ${_time(last!['backupCreatedAt'] as String?)} '
              'on ${_time(last['appliedAt'] as String?)}. Undo is available until '
              '${_time(last['undoUntil'] as String?, withYear: false)}.',
          action: TextButton(
            onPressed: _busy == null ? () => _undoRestore(last) : null,
            child: const Text('Undo restore'),
          ));
    }
    return Padding(padding: const EdgeInsets.fromLTRB(16, 16, 16, 0), child: notice);
  }

  Widget _connectionBlock(ThemeData theme) {
    final scheme = theme.colorScheme;
    final googleReady = _view?['oauthConfigured'] == true;
    final linkReady = _view?['linkConfigured'] == true;
    final configured = googleReady || linkReady;
    final viaLink = _connection['provider'] == 'SCRIPT';
    final narrow = MediaQuery.sizeOf(context).width < 560;
    final busy = _busy != null;

    final Widget button;
    if (!_connected && !_awaitingGoogle) {
      button = Wrap(spacing: 8, runSpacing: 8, children: [
        if (googleReady || !linkReady)
          FilledButton.icon(
            onPressed: googleReady && !busy ? _connect : null,
            icon: _busy == 'connect'
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.add_to_drive_outlined),
            label: const Text('Sign in with Google'),
          ),
        if (linkReady)
          (googleReady ? OutlinedButton.icon : FilledButton.icon)(
            onPressed: busy ? null : _connectLink,
            icon: const Icon(Icons.add_link),
            label: const Text('Use a Drive link'),
          ),
      ]);
    } else if (!_connected) {
      button = Row(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Text('Waiting for Google…', style: theme.textTheme.bodyMedium),
              TextButton(
                onPressed: () {
                  _stopPolling();
                  setState(() => _awaitingGoogle = false);
                },
                child: const Text('Cancel'),
              ),
            ]);
    } else {
      button = Wrap(spacing: 8, runSpacing: 8, children: [
        if (_connection['folderUrl'] != null)
          OutlinedButton.icon(
            onPressed: () => _open(_connection['folderUrl'] as String?),
            icon: const Icon(Icons.folder_open_outlined, size: 18),
            label: const Text('Open folder'),
          ),
        TextButton.icon(
          style: TextButton.styleFrom(foregroundColor: scheme.error),
          onPressed: busy ? null : _disconnect,
          icon: const Icon(Icons.link_off, size: 18),
          label: const Text('Disconnect'),
        ),
      ]);
    }

    final email = '${_connection['email'] ?? ''}';
    final identity = Row(children: [
      Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: _connected
              ? scheme.primaryContainer
              : scheme.surfaceContainerHighest,
          shape: BoxShape.circle,
        ),
        child: Icon(
          _connected ? Icons.cloud_done_outlined : Icons.cloud_outlined,
          color: _connected ? scheme.onPrimaryContainer : scheme.outline,
        ),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_connected ? 'Google Drive connected' : 'Google Drive',
              style: theme.textTheme.bodyLarge
                  ?.copyWith(fontWeight: FontWeight.w600)),
          Text(
            _connected
                ? '${email.isEmpty ? 'Connected account' : email}'
                    '${viaLink ? ' · via Drive link' : ''}'
                : 'Backups go to a “TPC Accounts Backups” folder. '
                    'Sign in with Google, or use a Drive link if you prefer not to sign in.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ]),
      ),
    ]);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!configured && !_connected) ...[
          _notice(theme,
              icon: Icons.info_outline,
              color: scheme.primary,
              text:
                  'Google Drive backups need a one-time server setup (see docs/BACKUP_SETUP.md). '
                  'You can still download a backup below.'),
          const SizedBox(height: 12),
        ],
        if (_needsReconnect) ...[
          _notice(theme,
              icon: Icons.error_outline,
              color: scheme.error,
              text: viaLink
                  ? 'The Drive link stopped working (the script was deleted or changed), so backups are paused.'
                  : 'Google access was removed or expired, so backups are paused.',
              action: FilledButton.tonal(
                onPressed: (viaLink ? linkReady : googleReady) && _busy == null
                    ? _reconnect
                    : null,
                child: const Text('Reconnect'),
              )),
          const SizedBox(height: 12),
        ],
        if (narrow) ...[
          identity,
          const SizedBox(height: 12),
          Align(alignment: Alignment.centerLeft, child: button),
        ] else
          Row(children: [Expanded(child: identity), button]),
      ]),
    );
  }

  Widget _scheduleBlock(ThemeData theme) {
    final scheme = theme.colorScheme;
    final enabled = _value('enabled') == true;
    final next = _view?['nextRunAt'] as String?;
    final dueNow = _view?['dueNow'] == true;
    final schedule = _draft == null
        ? (!enabled
            ? 'Off. Turn on to back up automatically every month.'
            : _needsReconnect
                ? 'Paused until Google Drive is reconnected.'
                : dueNow
                    ? 'This month’s backup is due and will run within 10 minutes.'
                    : next != null
                        ? 'Next backup: ${_time(next)}'
                        : 'Scheduled monthly.')
        : 'Save to apply your changes.';

    InputDecoration field(String label) => InputDecoration(
          labelText: label,
          isDense: true,
          border: const OutlineInputBorder(),
        );
    final fields = [
      DropdownButtonFormField<int>(
        initialValue: _value('dayOfMonth') as int? ?? 1,
        decoration: field('Day of month'),
        items: [
          for (var d = 1; d <= 28; d++)
            DropdownMenuItem(value: d, child: Text(_ordinal(d))),
        ],
        onChanged: (v) => _edit('dayOfMonth', v),
      ),
      DropdownButtonFormField<int>(
        initialValue: _value('hour') as int? ?? 2,
        decoration: field('Time'),
        items: [
          for (var h = 0; h < 24; h++)
            DropdownMenuItem(
                value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
        ],
        onChanged: (v) => _edit('hour', v),
      ),
      DropdownButtonFormField<int>(
        initialValue: _retention.contains(_value('retention'))
            ? _value('retention') as int
            : 12,
        decoration: field('Keep in Drive'),
        items: [
          for (final r in _retention)
            DropdownMenuItem(
                value: r,
                child: Text(r == 0 ? 'All backups' : 'Last $r backups')),
        ],
        onChanged: (v) => _edit('retention', v),
      ),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          secondary: const Icon(Icons.event_repeat_outlined),
          title: const Text('Automatic monthly backup'),
          subtitle: Text(schedule),
          value: enabled,
          onChanged:
              _busy == null && !_needsReconnect ? (v) => _edit('enabled', v) : null,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: LayoutBuilder(builder: (context, constraints) {
            final columns = constraints.maxWidth >= 600 ? 3 : 1;
            final width = (constraints.maxWidth - (columns - 1) * 12) / columns;
            return Wrap(spacing: 12, runSpacing: 12, children: [
              for (final f in fields) SizedBox(width: width, child: f),
            ]);
          }),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Text(
            'Times use the workspace time zone ($_timeZone). Older backups move to the Drive trash.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 4),
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          secondary: const Icon(Icons.attach_file),
          title: const Text('Include uploaded documents'),
          subtitle: const Text(
              'Logos, seals, signatures and attachments, up to 80 MB per backup.'),
          value: _value('includeDocuments') == true,
          onChanged: _busy == null ? (v) => _edit('includeDocuments', v) : null,
        ),
        if (_draft != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(
                onPressed:
                    _busy == null ? () => setState(() => _draft = null) : null,
                child: const Text('Discard'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy == null ? _save : null,
                icon: _busy == 'save'
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.save_outlined, size: 18),
                label: const Text('Save schedule'),
              ),
            ]),
          ),
      ]),
    );
  }

  Widget _actionsBlock(ThemeData theme) {
    final scheme = theme.colorScheme;
    final canRun = _connected && !_needsReconnect && !_running && _busy == null;
    Widget spinner() => const SizedBox(
        width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2));
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 12, runSpacing: 12, children: [
          if (_connected)
            FilledButton.tonalIcon(
              onPressed: canRun ? _runNow : null,
              icon: _busy == 'run' || _running
                  ? spinner()
                  : const Icon(Icons.cloud_upload_outlined),
              label: Text(_running ? 'Backing up…' : 'Back up to Drive now'),
            ),
          OutlinedButton.icon(
            onPressed: _busy == null ? _download : null,
            icon: _busy == 'download'
                ? spinner()
                : const Icon(Icons.download_outlined),
            label: const Text('Download backup (.zip)'),
          ),
          OutlinedButton.icon(
            onPressed: _busy == null && _view?['activeRestore'] == null
                ? _restoreFile
                : null,
            icon: const Icon(Icons.upload_file_outlined),
            label: const Text('Restore from file…'),
          ),
        ]),
        const SizedBox(height: 8),
        Text(
          'Each backup is a ZIP with every record, including deleted ones, plus company settings. '
          'Downloads contain records only. To restore a Drive backup, use the restore button '
          'next to it below.',
          style:
              theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ]),
    );
  }

  Widget _historyBlock(ThemeData theme) {
    final scheme = theme.colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final green = dark ? AppTheme.zohoGreen : AppTheme.zohoGreenDark;
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text('RECENT BACKUPS',
              style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.primary,
                  letterSpacing: .8,
                  fontWeight: FontWeight.w600)),
        ),
        const SizedBox(height: 4),
        for (final run in _runs) _runTile(theme, run, green),
      ]),
    );
  }

  Widget _runTile(ThemeData theme, Map<String, dynamic> run, Color green) {
    final scheme = theme.colorScheme;
    final status = run['status'];
    final failed = status == 'FAILED';
    final running = status == 'RUNNING';
    final details = <String>[
      run['trigger'] == 'SCHEDULED' ? 'Scheduled' : 'Manual',
      if (!failed && !running && run['sizeBytes'] != null)
        _size(run['sizeBytes'] as num),
      if (!failed && !running && run['recordCount'] != null)
        '${NumberFormat.decimalPattern().format(run['recordCount'])} records',
    ].join(' · ');
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      leading: running
          ? const SizedBox(
              width: 22,
              height: 22,
              child: Padding(
                padding: EdgeInsets.all(2),
                child: CircularProgressIndicator(strokeWidth: 2),
              ))
          : Icon(failed ? Icons.error_outline : Icons.check_circle,
              color: failed ? scheme.error : green),
      title: Text(running
          ? 'Backing up… started ${_time(run['startedAt'] as String?, withYear: false)}'
          : _time((run['finishedAt'] ?? run['startedAt']) as String?)),
      subtitle: Text(
        failed ? '$details · ${run['errorMessage'] ?? 'Failed'}' : details,
        style: failed ? TextStyle(color: scheme.error) : null,
      ),
      trailing: run['fileUrl'] == null
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(
                tooltip: 'Restore this backup',
                icon: const Icon(Icons.settings_backup_restore, size: 20),
                onPressed: _busy == null &&
                        _view?['activeRestore'] == null &&
                        _connected &&
                        !_needsReconnect
                    ? () => _restoreRun(run)
                    : null,
              ),
              IconButton(
                tooltip: 'Open in Google Drive',
                icon: const Icon(Icons.open_in_new, size: 20),
                onPressed: () => _open(run['fileUrl'] as String?),
              ),
            ]),
    );
  }
}
