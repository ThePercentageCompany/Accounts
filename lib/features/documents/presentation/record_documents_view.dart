import 'package:tpc_invoice/core/utils/html_document_output.dart';
import 'package:tpc_invoice/features/documents/data/invoice_document.dart';
import 'package:tpc_invoice/core/widgets/loading.dart';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:async';
import 'package:tpc_invoice/features/documents/data/html_document_design.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/widgets/forms/mobile_components.dart';
import 'package:tpc_invoice/core/utils/file_download.dart';
import 'package:tpc_invoice/features/documents/data/document_upload_queue.dart';
import 'package:tpc_invoice/features/accounting/data/record_write_queue.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/documents/data/shared_record_pdf.dart';
import 'package:tpc_invoice/core/utils/record_order.dart';

const documentSections = [
  'Tasks',
  'CompanyProfile',
  'Invoices',
  'CreditNotes',
  'Receipts',
  'Quotations',
  'Income',
  'Expenses',
  'Employees',
  'Payroll',
  'Payslips',
  'Assets',
];

class RecordDocumentsView extends StatefulWidget {
  const RecordDocumentsView({
    super.key,
    required this.api,
    required this.companyId,
    required this.section,
    required this.record,
    this.employee = false,
    this.uploads,
    this.writes,
  });
  final SaasApi api;
  final String companyId, section;
  final Map<String, dynamic> record;
  final bool employee;
  final DocumentUploadQueue? uploads;
  final RecordWriteQueue? writes;
  @override
  State<RecordDocumentsView> createState() => _RecordDocumentsViewState();
}

class _RecordDocumentsViewState extends State<RecordDocumentsView> {
  List<Map<String, dynamic>> documents = [];
  bool busy = false;
  bool _hasLoaded = false;
  bool _reading = false;
  int _lastLocalCount = 0;
  String? _watchedPath;
  String get _path =>
      '/v1/${widget.employee ? 'employee/' : ''}companies/${widget.companyId}/documents?section=${Uri.encodeQueryComponent(widget.section)}&recordId=${Uri.encodeQueryComponent(_recordId)}';
  bool _cacheScheduled = false;
  Map<String, dynamic>? _snapshot;
  void _cacheChanged() {
    if (_cacheScheduled) return;
    _cacheScheduled = true;
    scheduleMicrotask(() {
      _cacheScheduled = false;
      if (!mounted) return;
      final state = widget.api.cache.state(_path);
      final data = state?.data;
      if (data == null) {
        if (widget.api.cache.scope == null ||
            state?.error is SaasApiException &&
                (state!.error as SaasApiException).status == 403) {
          setState(() => documents = []);
        }
        return;
      }
      if (identical(data, _snapshot)) return;
      _snapshot = data;
      setState(() {
        _hasLoaded = true;
        documents = (data['documents'] as List? ?? [])
            .map((r) => Map<String, dynamic>.from(r as Map))
            .toList();
      });
    });
  }

  String get _recordId =>
      '${widget.uploads?.box?.data['ids'][widget.record['recordId']] ?? widget.record['recordId']}';
  List<Map<String, dynamic>> get _localDocuments =>
      widget.uploads?.box?.pending
          .where((op) =>
              op['table'] == 'Documents' &&
              (op['values'] as Map)['section'] == widget.section &&
              (op['values'] as Map)['relatedRecordId'] ==
                  (widget.uploads?.box?.data['ids']
                          [widget.record['recordId']] ??
                      widget.record['recordId']))
          .map((op) => <String, dynamic>{
                ...Map<String, dynamic>.from(op['values'] as Map),
                'documentId': op['localId'],
                '_localData': (op['values'] as Map)['data']
              })
          .toList() ??
      [];
  void _localChanged() {
    if (mounted) {
      final count = _localDocuments.length;
      final acknowledged = count < _lastLocalCount;
      _lastLocalCount = count;
      setState(() {});
      if (acknowledged) _load(force: true).ignore();
    }
  }

  String? error;
  bool get logo => widget.section == 'CompanyProfile';
  // Generated files carry the document number (INV-2026-000001.pdf); records
  // that are still local-only keep the section and id fallback.
  String get _fileBase {
    final number = '${widget.record['number'] ?? ''}'.trim();
    return number.isEmpty
        ? '${widget.section}-${widget.record['recordId']}'
        : number;
  }

  Future<void> _exportHtml() => _run(() async {
        final html = await savedRecordHtml(
          widget.api,
          widget.companyId,
          widget.section,
          _recordId,
          employee: widget.employee,
        );
        await downloadFile(
          Uint8List.fromList(utf8.encode(html)),
          filename: '$_fileBase.html',
          mimeType: 'text/html',
        );
      });
  @override
  void initState() {
    super.initState();
    widget.uploads?.box?.addListener(_localChanged);
    widget.api.cache.addListener(_cacheChanged);
    _load();
  }

  @override
  void dispose() {
    widget.uploads?.box?.removeListener(_localChanged);
    widget.api.cache.removeListener(_cacheChanged);
    if (_watchedPath != null) widget.api.cache.deactivate(_watchedPath!);
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is SaasApiException
              ? e.message
              : 'Could not complete this action. Retry when connected.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _read({bool force = true}) async {
    if (_watchedPath != _path) {
      if (_watchedPath != null) widget.api.cache.deactivate(_watchedPath!);
      _watchedPath = _path;
      widget.api.cache.activate(_watchedPath!);
    }
    final result = await widget.api.documents(
      widget.companyId,
      widget.section,
      _recordId,
      employee: widget.employee,
      force: force,
    );
    if (mounted) {
      setState(() {
        _hasLoaded = true;
        documents = (result['documents'] as List)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList();
      });
    }
  }

  Future<void> _load({bool force = false}) async {
    if (_reading) return;
    setState(() => _reading = true);
    try {
      if (!_recordId.startsWith('local_')) await _read(force: force);
    } catch (e) {
      if (mounted && documents.isEmpty && _localDocuments.isEmpty) {
        setState(() => error =
            'Previously opened documents remain available when connected.');
      }
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _deleteDocument(Map<String, dynamic> doc) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete document?'),
        content: Text('Delete ${doc['name']}?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(() async {
      await widget.api.deleteDocument(widget.companyId, doc['documentId'],
          employee: widget.employee);
      await _read();
    });
  }

  Future<void> _upload() => _run(() async {
        final picked = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions:
              logo ? ['png', 'jpg', 'jpeg'] : ['pdf', 'png', 'jpg', 'jpeg'],
          withData: true,
        );
        if (picked == null) return;
        final file = picked.files.single;
        final mime = switch (file.extension?.toLowerCase()) {
          'png' => 'image/png',
          'jpg' || 'jpeg' => 'image/jpeg',
          'pdf' => 'application/pdf',
          _ => '',
        };
        if (file.bytes == null || mime.isEmpty) {
          throw const SaasApiException(
            'DOCUMENT_TYPE',
            'Choose a PNG, JPEG or PDF file.',
          );
        }
        await widget.uploads!.enqueue(
          name: file.name,
          mimeType: mime,
          section: widget.section,
          recordId: _recordId,
          bytes: file.bytes!,
        );
        await widget.uploads!.syncInBackground();
        if (widget.api.offlineEnabled) {
          unawaited(_read().catchError((Object _) {}));
        } else {
          await _read();
        }
      });
  Future<Uint8List> _pdfBytes() async {
    return sharedRecordPdf(
      widget.api,
      widget.companyId,
      widget.section,
      _recordId,
      employee: widget.employee,
    );
  }

  /// Download and Print both use the saved company HTML design where this
  /// platform can render it; elsewhere Download keeps the on-device PDF.
  bool get _usesHtmlDesign =>
      htmlDocumentSections.contains(widget.section) &&
      htmlDocumentOutputSupported;

  Future<void> _openDesign({required bool download}) => _run(() async {
        if (_recordId.startsWith('local_')) {
          throw const SaasApiException(
            'RECORD_PENDING',
            'Sync this record first to use the company document design.',
          );
        }
        final html = await savedRecordHtml(
            widget.api, widget.companyId, widget.section, _recordId,
            employee: widget.employee);
        final output = await openHtmlDocument(html, title: _fileBase);
        if (!mounted) return;
        final message = switch (output) {
          HtmlDocumentOutput.printDialog => download
              ? 'In the print dialog, choose "Save as PDF" as the destination.'
              : null,
          HtmlDocumentOutput.openedInBrowser => download
              ? 'Opened in your browser. Press Ctrl+P and choose "Save as PDF".'
              : 'Opened in your browser. Press Ctrl+P to print.',
        };
        if (message != null) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(SnackBar(content: Text(message)));
        }
      });

  Future<void> _downloadPdf() => _usesHtmlDesign
      ? _openDesign(download: true)
      : _run(() async {
          await downloadFile(await _pdfBytes(),
              filename: '$_fileBase.pdf', mimeType: 'application/pdf');
        });
  Future<void> _printDesign() => _openDesign(download: false);
  Future<void> _generate() => _run(() async {
        final bytes = await _pdfBytes();
        await widget.uploads!.enqueue(
          name: '$_fileBase.pdf',
          mimeType: 'application/pdf',
          section: widget.section,
          recordId: _recordId,
          bytes: bytes,
        );
        await widget.uploads!.syncInBackground();
        if (widget.api.offlineEnabled) {
          unawaited(_read().catchError((Object _) {}));
        } else {
          await _read();
        }
      });
  Future<void> _open(Map<String, dynamic> doc) async {
    Uint8List? preview;
    await _run(() async {
      final bytes = doc['_localData'] != null
          ? base64Decode(doc['_localData'])
          : await widget.api.document(
              widget.companyId,
              doc['documentId'],
              employee: widget.employee,
            );
      if (_isImage(doc)) {
        preview = bytes;
      } else {
        await downloadFile(
          bytes,
          filename: doc['name'],
          mimeType: doc['mimeType'],
        );
      }
    });
    if (preview != null && mounted) {
      await _showPreview(doc, preview!);
    }
  }

  Future<void> _showPreview(Map<String, dynamic> doc, Uint8List bytes) =>
      showDialog<void>(
        context: context,
        builder: (context) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720, maxHeight: 640),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${doc['name']}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Download',
                        onPressed: () => downloadFile(
                          bytes,
                          filename: doc['name'],
                          mimeType: doc['mimeType'],
                        ),
                        icon: const Icon(Icons.download_outlined),
                      ),
                      IconButton(
                        tooltip: 'Close preview',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Flexible(
                  child: ColoredBox(
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: InteractiveViewer(
                      maxScale: 5,
                      child: Center(
                        child: Image.memory(
                          bytes,
                          semanticLabel: '${doc['name']}',
                          fit: BoxFit.contain,
                          errorBuilder: (_, _, _) => const Padding(
                            padding: EdgeInsets.all(32),
                            child: Text('Image could not be displayed.'),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

  static bool _isImage(Map<String, dynamic> doc) =>
      '${doc['mimeType']}'.startsWith('image/');

  static String _typeLabel(Map<String, dynamic> doc) =>
      switch ('${doc['mimeType']}') {
        'application/pdf' => 'PDF',
        'image/png' => 'PNG image',
        'image/jpeg' => 'JPEG image',
        final other when other.contains('/') =>
          other.split('/').last.toUpperCase(),
        _ => 'File',
      };

  static String _sizeLabel(Object? value) {
    final bytes = int.tryParse('${value ?? ''}');
    if (bytes == null || bytes < 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// Company profile image slots applied to generated documents.
  static const brandingRoles = <(String field, String label, IconData icon)>[
    ('logoDocumentId', 'Logo', Icons.business_outlined),
    ('sealDocumentId', 'Company seal', Icons.verified_outlined),
    ('managerSignatureDocumentId', 'Manager signature', Icons.draw_outlined),
    (
      'accountantSignatureDocumentId',
      'Accountant signature',
      Icons.edit_note_outlined
    ),
  ];

  String _assigned(String field) => '${widget.record[field] ?? ''}';

  Future<void> _editSignatureRules() async {
    final encoded = await showDialog<String>(
      context: context,
      builder: (_) => SignatureRulesDialog(
        rules: SignatureRule.parseAll(widget.record['documentSignatureRules']),
        available: {
          for (final role in brandingRoles)
            role.$1: _assigned(role.$1).isNotEmpty,
        },
      ),
    );
    if (encoded == null || !mounted) return;
    await _assign('documentSignatureRules', 'Signature settings', encoded);
  }

  /// Sets ([id] non-empty) or clears one branding slot. The dialog closes
  /// afterwards so the next change starts from the saved profile version.
  Future<void> _assign(String field, String label, String id) async {
    var saved = false;
    await _run(() async {
      // Read the current version; the durable update still detects concurrent edits.
      final data = await widget.api.records(widget.companyId, 'CompanyProfile');
      final profile = (data['records'] as List).single;
      await widget.writes!.enqueue(
        'CompanyProfile',
        'update',
        {field: id},
        recordId: 'company',
        expectedVersion: int.parse('${profile['recordVersion']}'),
      );
      await widget.writes!.syncInBackground();
      saved = true;
    });
    if (!saved || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.pop(context);
    messenger?.showSnackBar(SnackBar(
      content: Text(id.isEmpty ? '$label removed.' : '$label updated.'),
    ));
  }

  bool get _canGenerate => const [
        'Invoices',
        'Quotations',
        'CreditNotes',
        'Receipts',
        'Payroll',
        'Assets',
      ].contains(widget.section);

  bool get _canDownloadPdf =>
      htmlDocumentSections.contains(widget.section) ||
      widget.section == 'Assets';

  bool get _canExportHtml =>
      !widget.employee && htmlDocumentSections.contains(widget.section);

  bool get _canPrint => _usesHtmlDesign;

  Widget _errorBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.only(bottom: 16),
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline, color: scheme.onErrorContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                error!,
                style: TextStyle(color: scheme.onErrorContainer),
              ),
            ),
            IconButton(
              tooltip: 'Dismiss',
              onPressed: () => setState(() => error = null),
              icon: Icon(Icons.close, size: 18, color: scheme.onErrorContainer),
            ),
          ],
        ),
      ),
    );
  }

  Widget _actions(BuildContext context) {
    final buttons = <Widget>[
      if (widget.uploads != null)
        LoadingButton.icon(
          onPressed: busy ? null : _upload,
          icon: const Icon(Icons.upload_file),
          label: Text(logo ? 'Upload image' : 'Upload document'),
        ),
      if (widget.uploads != null && _canGenerate)
        LoadingButton.outlinedIcon(
          onPressed: busy ? null : _generate,
          icon: const Icon(Icons.attach_file),
          label: const Text('Create and attach PDF'),
        ),
      if (_canDownloadPdf)
        LoadingButton.outlinedIcon(
          onPressed: busy ? null : _downloadPdf,
          icon: const Icon(Icons.picture_as_pdf_outlined),
          label: const Text('Download PDF'),
        ),
      if (_canPrint)
        LoadingButton.outlinedIcon(
          onPressed: busy ? null : _printDesign,
          icon: const Icon(Icons.print_outlined),
          label: const Text('Print'),
        ),
      if (_canExportHtml)
        PopupMenuButton<String>(
          tooltip: 'More actions',
          enabled: !busy,
          icon: const Icon(Icons.more_vert),
          onSelected: (_) => _exportHtml(),
          itemBuilder: (_) => const [
            PopupMenuItem(
              value: 'export',
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.code),
                title: Text('Export custom HTML'),
              ),
            ),
          ],
        ),
    ];
    if (buttons.isEmpty) return const SizedBox.shrink();
    final hint = htmlDocumentSections.contains(widget.section)
        ? (_usesHtmlDesign
            ? 'Download and Print use your saved company HTML design, including logo, seal and signatures.'
            : 'PDFs are generated on this device in the standard layout.')
        : logo
            ? 'Upload a PNG or JPEG, then choose "Use as" to set it as the logo, seal or a signature.'
            : 'Attach PDF, PNG or JPEG files to this record.';
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: buttons,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.info_outline,
                  size: 16, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  hint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context, int count) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Text(
          logo ? 'Uploaded images' : 'Attachments',
          style:
              theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        if (_hasLoaded || count > 0) ...[
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: theme.colorScheme.secondaryContainer,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              '$count',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
        const Spacer(),
        if (busy && _hasLoaded)
          const Padding(
            padding: EdgeInsets.only(right: 8),
            child: AppActivityIndicator(radius: 8),
          ),
        LoadingButton.iconOnly(
          tooltip: 'Refresh',
          onPressed: busy ? null : () => _load(force: true),
          icon: const Icon(Icons.refresh),
        ),
      ],
    );
  }

  Widget _emptyState(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              logo ? Icons.image_outlined : Icons.folder_open_outlined,
              size: 48,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 12),
            Text(
              logo ? 'No images uploaded yet' : 'No documents attached',
              style: theme.textTheme.titleSmall,
            ),
            if (widget.uploads != null) ...[
              const SizedBox(height: 4),
              Text(
                logo
                    ? 'Upload your logo, company seal and signature images.'
                    : 'Upload a file or create a PDF to attach it here.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _documentTile(BuildContext context, Map<String, dynamic> doc) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final pending = doc['_localData'] != null;
    final image = _isImage(doc);
    final id = '${doc['documentId']}';
    final roles = logo
        ? brandingRoles.where((role) => _assigned(role.$1) == id).toList()
        : const <(String, String, IconData)>[];
    final canAssign = logo && widget.writes != null && image && !pending;
    final canDelete =
        doc['canDelete'] == true || (!widget.employee && !pending);
    final details = [
      _typeLabel(doc),
      _sizeLabel(doc['byteLength']),
    ].where((part) => part.isNotEmpty).join(' · ');
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: busy ? null : () => _open(doc),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: image
                      ? scheme.tertiaryContainer
                      : scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  image ? Icons.image_outlined : Icons.picture_as_pdf_outlined,
                  color: image
                      ? scheme.onTertiaryContainer
                      : scheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${doc['name']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          details,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        if (pending)
                          _tag(context, Icons.cloud_upload_outlined,
                              'Waiting to upload'),
                        for (final role in roles)
                          _tag(context, Icons.check_circle_outline, role.$2),
                      ],
                    ),
                  ],
                ),
              ),
              if (canAssign)
                PopupMenuButton<(String, String, IconData)>(
                  tooltip: 'Use as logo, seal or signature',
                  enabled: !busy,
                  onSelected: (role) => _assign(role.$1, role.$2, id),
                  itemBuilder: (_) => [
                    for (final role in brandingRoles)
                      PopupMenuItem(
                        value: role,
                        enabled: _assigned(role.$1) != id,
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(role.$3),
                          title: Text('Use as ${role.$2.toLowerCase()}'),
                          trailing: _assigned(role.$1) == id
                              ? const Icon(Icons.check, size: 18)
                              : null,
                        ),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('Use as',
                            style: theme.textTheme.labelLarge
                                ?.copyWith(color: scheme.primary)),
                        Icon(Icons.arrow_drop_down, color: scheme.primary),
                      ],
                    ),
                  ),
                ),
              IconButton(
                tooltip: image ? 'Preview' : 'Download',
                onPressed: busy ? null : () => _open(doc),
                icon: Icon(
                  image ? Icons.visibility_outlined : Icons.download_outlined,
                ),
              ),
              if (canDelete)
                IconButton(
                  tooltip: 'Delete document',
                  onPressed: busy ? null : () => _deleteDocument(doc),
                  icon: Icon(Icons.delete_outline, color: scheme.error),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _tag(BuildContext context, IconData icon, String label) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: theme.colorScheme.primary),
        const SizedBox(width: 4),
        Text(
          label,
          style: theme.textTheme.labelSmall
              ?.copyWith(color: theme.colorScheme.primary),
        ),
      ],
    );
  }

  /// Which logo / seal / signature slots are filled, with a clear action.
  Widget _brandingSlots(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Applied to generated documents',
            style: theme.textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final role in brandingRoles)
                _assigned(role.$1).isEmpty
                    ? Chip(
                        avatar: Icon(role.$3,
                            size: 18, color: theme.colorScheme.outline),
                        label: Text('${role.$2}: not set'),
                        labelStyle: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant),
                        side:
                            BorderSide(color: theme.colorScheme.outlineVariant),
                      )
                    : InputChip(
                        avatar: Icon(Icons.check_circle,
                            size: 18, color: theme.colorScheme.primary),
                        label: Text(role.$2),
                        selected: true,
                        showCheckmark: false,
                        onPressed: null,
                        deleteButtonTooltipMessage: 'Remove ${role.$2}',
                        onDeleted: widget.writes == null || busy
                            ? null
                            : () => _assign(role.$1, role.$2, ''),
                      ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Choose which document types carry the seal and each signature. Drafts stay unsigned. Use PNG images with a transparent background for the best result.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          if (widget.writes != null) ...[
            const SizedBox(height: 8),
            LoadingButton.outlinedIcon(
              onPressed: busy ? null : _editSignatureRules,
              icon: const Icon(Icons.tune),
              label: const Text('Seal & signatures per document type'),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final all = newestRecordsFirst([...documents, ..._localDocuments]);
    final Widget list;
    if (_reading && !_hasLoaded && _localDocuments.isEmpty) {
      list = const CenteredLoading(label: 'Loading documents');
    } else if (all.isEmpty) {
      list = _emptyState(context);
    } else {
      list = ListView(
        padding: const EdgeInsets.only(top: 12),
        children: [for (final doc in all) _documentTile(context, doc)],
      );
    }
    return AdaptiveFormDialog(
      title: Text(logo ? 'Logo, seal & signatures' : 'Record documents'),
      content: SizedBox(
        width: 600,
        height: logo ? 600 : 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (error != null) _errorBanner(context),
            if (logo) _brandingSlots(context),
            _actions(context),
            _header(context, all.length),
            const Divider(height: 16),
            Expanded(child: list),
          ],
        ),
      ),
      actions: [
        LoadingButton.text(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

/// Grid of document types × seal / manager / accountant. Pops the encoded
/// rule string ("Invoices:SM;Quotations:S;...") on save.
class SignatureRulesDialog extends StatefulWidget {
  const SignatureRulesDialog({
    super.key,
    required this.rules,
    required this.available,
  });
  final Map<String, SignatureRule> rules;

  /// Branding field → whether an image is set, to flag unset columns.
  final Map<String, bool> available;
  @override
  State<SignatureRulesDialog> createState() => _SignatureRulesDialogState();
}

class _SignatureRulesDialogState extends State<SignatureRulesDialog> {
  late final rules = Map<String, SignatureRule>.of(widget.rules);

  static const _columns = [
    ('seal', 'Seal', 'sealDocumentId'),
    ('manager', 'Manager', 'managerSignatureDocumentId'),
    ('accountant', 'Accountant', 'accountantSignatureDocumentId'),
  ];

  bool _value(SignatureRule rule, String key) => switch (key) {
        'seal' => rule.seal,
        'manager' => rule.manager,
        _ => rule.accountant,
      };

  SignatureRule _set(SignatureRule rule, String key, bool value) =>
      switch (key) {
        'seal' => rule.copyWith(seal: value),
        'manager' => rule.copyWith(manager: value),
        _ => rule.copyWith(accountant: value),
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final missing = [
      for (final column in _columns)
        if (widget.available[column.$3] != true) column.$2.toLowerCase(),
    ];
    return AdaptiveFormDialog(
      title: const Text('Seal & signatures per document type'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Ticked items are added automatically to issued documents of that type.',
                style: theme.textTheme.bodyMedium,
              ),
              if (missing.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  'No ${missing.join(', ')} image is set yet, so ticking ${missing.length == 1 ? 'it' : 'them'} has no effect until you upload one.',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.error),
                ),
              ],
              const SizedBox(height: 12),
              Table(
                columnWidths: const {0: FlexColumnWidth(2)},
                defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                children: [
                  TableRow(
                    decoration: BoxDecoration(
                      border: Border(
                        bottom:
                            BorderSide(color: theme.colorScheme.outlineVariant),
                      ),
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child:
                            Text('Document', style: theme.textTheme.labelLarge),
                      ),
                      for (final column in _columns)
                        Center(
                          child: Text(column.$2,
                              style: theme.textTheme.labelLarge),
                        ),
                    ],
                  ),
                  for (final type in signatureDocumentTypes.entries)
                    TableRow(
                      children: [
                        Text(type.value),
                        for (final column in _columns)
                          Center(
                            child: Checkbox(
                              value: _value(rules[type.key]!, column.$1),
                              semanticLabel: '${column.$2} on ${type.value}',
                              onChanged: (value) => setState(() =>
                                  rules[type.key] = _set(rules[type.key]!,
                                      column.$1, value ?? false)),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        LoadingButton.text(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        LoadingButton(
          onPressed: () =>
              Navigator.pop(context, SignatureRule.encodeAll(rules)),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class PrivateCompanyLogo extends StatefulWidget {
  const PrivateCompanyLogo({
    super.key,
    required this.api,
    required this.companyId,
    required this.documentId,
    this.employee = false,
    this.height = 100,
  });
  final SaasApi api;
  final String companyId, documentId;
  final bool employee;
  final double height;
  @override
  State<PrivateCompanyLogo> createState() => _PrivateCompanyLogoState();
}

class _PrivateCompanyLogoState extends State<PrivateCompanyLogo> {
  late final content = widget.api.document(
    widget.companyId,
    widget.documentId,
    employee: widget.employee,
  );
  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
        future: content,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return widget.height < 100
                ? const Tooltip(
                    message: 'Logo unavailable. Refresh to retry.',
                    child: Icon(Icons.broken_image_outlined))
                : const Text('Logo unavailable. Refresh to retry.');
          }
          if (!snapshot.hasData) {
            return const SizedBox(height: 40, child: CenteredLoading());
          }
          return Image.memory(
            snapshot.data!,
            height: widget.height,
            fit: BoxFit.contain,
            semanticLabel: 'Company logo',
            errorBuilder: (_, _, _) => widget.height < 100
                ? const Icon(Icons.broken_image_outlined)
                : const Text('Logo could not be displayed.'),
          );
        },
      );
}
