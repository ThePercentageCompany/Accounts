import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';

/// Connects Google Drive without Google sign-in: the admin deploys a small
/// Apps Script in their own Google account and pastes its web app link.
/// Pops the updated backup view once the link is checked and saved.
class DriveLinkDialog extends StatefulWidget {
  const DriveLinkDialog(
      {super.key, required this.api, required this.companyId});
  final SaasApi api;
  final String companyId;

  static final _url = RegExp(
      r'^https://script\.google\.com/(?:a/macros/[A-Za-z0-9.-]+|macros)/s/[A-Za-z0-9_-]{20,200}/exec$');
  static bool validUrl(String value) => _url.hasMatch(value.trim());

  @override
  State<DriveLinkDialog> createState() => _DriveLinkDialogState();
}

class _DriveLinkDialogState extends State<DriveLinkDialog> {
  Map<String, dynamic>? _script;
  String? _error;
  bool _copied = false, _connecting = false;
  final _link = TextEditingController();

  @override
  void initState() {
    super.initState();
    _link.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final script = await widget.api.driveLinkScript(widget.companyId);
      if (mounted) setState(() => _script = script);
    } on SaasApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: '${_script!['script']}'));
    if (mounted) setState(() => _copied = true);
  }

  Future<void> _connect() async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      final view = await widget.api.connectDriveLink(
          widget.companyId, _link.text, '${_script!['secret']}');
      if (mounted) Navigator.pop(context, view);
    } on SaasApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final link = _link.text.trim();
    final validLink = DriveLinkDialog.validUrl(link);

    Widget step(int n, String title, Widget body) => Padding(
          padding: const EdgeInsets.only(bottom: 18),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            CircleAvatar(
              radius: 13,
              backgroundColor: scheme.primaryContainer,
              child: Text('$n',
                  style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onPrimaryContainer,
                      fontWeight: FontWeight.w700)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: theme.textTheme.bodyLarge
                            ?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 6),
                    body,
                  ]),
            ),
          ]),
        );
    final muted =
        theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);

    final Widget content;
    if (_script == null) {
      content = _error == null
          ? const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()))
          : Text(_error!, style: TextStyle(color: scheme.error));
    } else {
      content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
                'No Google sign-in needed. You add a small script to your own Google '
                'account, and backups are saved by it into the folder '
                '“${_script!['folderName']}” in your Drive.',
                style: muted),
            const SizedBox(height: 18),
            step(
                1,
                'Copy the backup script',
                Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        constraints: const BoxConstraints(maxHeight: 120),
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText('${_script!['script']}',
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(fontFamily: 'monospace')),
                        ),
                      ),
                      const SizedBox(height: 8),
                      FilledButton.tonalIcon(
                        onPressed: _copy,
                        icon: Icon(_copied ? Icons.check : Icons.copy, size: 18),
                        label: Text(_copied ? 'Copied' : 'Copy script'),
                      ),
                      const SizedBox(height: 4),
                      Text('It contains a private key for this company. Do not share it.',
                          style: muted),
                    ])),
            step(
                2,
                'Paste it into a new Google Apps Script project',
                Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          'Open Apps Script while signed in to the Google account that should keep the '
                          'backups. Delete the sample code, paste the script, then press Save (Ctrl+S).',
                          style: muted),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: () => launchUrl(Uri.parse('https://script.new'),
                            mode: LaunchMode.externalApplication,
                            webOnlyWindowName: '_blank'),
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('Open Apps Script'),
                      ),
                    ])),
            step(
                3,
                'Deploy it as a web app',
                Text(
                    'Select Deploy → New deployment → the gear icon → Web app. Set '
                    '“Execute as” to Me and “Who has access” to Anyone, then select Deploy. '
                    'Allow access when Google asks. If Google says the app is not verified, '
                    'select Advanced → Go to the project: it is your own script.',
                    style: muted)),
            step(
                4,
                'Paste the web app link here',
                TextField(
                  controller: _link,
                  enabled: !_connecting,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    hintText: 'https://script.google.com/macros/s/…/exec',
                    isDense: true,
                    border: const OutlineInputBorder(),
                    errorText: link.isNotEmpty && !validLink
                        ? 'Paste the “Web app” link ending in /exec'
                        : null,
                  ),
                  onSubmitted: (_) =>
                      validLink && !_connecting ? _connect() : null,
                )),
            if (_error != null)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(_error!,
                    style: TextStyle(color: scheme.onErrorContainer)),
              ),
          ]);
    }

    return AlertDialog(
      icon: const Icon(Icons.add_link),
      title: const Text('Connect with a Drive link'),
      content: SizedBox(
          width: 560, child: SingleChildScrollView(child: content)),
      actions: [
        TextButton(
            onPressed: _connecting ? null : () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton.icon(
          onPressed:
              _script != null && validLink && !_connecting ? _connect : null,
          icon: _connecting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.link),
          label: Text(_connecting ? 'Checking link…' : 'Connect'),
        ),
      ],
    );
  }
}
