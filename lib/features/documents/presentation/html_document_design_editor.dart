import 'package:tpc_invoice/features/documents/data/html_document_placeholders.dart';
import 'package:tpc_invoice/core/widgets/forms/validated_text_field.dart';
import 'package:tpc_invoice/core/widgets/loading.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/utils/file_download.dart';
import 'package:tpc_invoice/core/widgets/forms/mobile_components.dart';
import 'package:tpc_invoice/features/documents/data/html_document_design.dart';

class HtmlDocumentDesignEditor extends StatefulWidget {
  const HtmlDocumentDesignEditor({
    super.key,
    required this.store,
    required this.preview,
  });
  final HtmlDocumentDesignStore store;
  final Future<String> Function(String) preview;
  @override
  State<HtmlDocumentDesignEditor> createState() =>
      _HtmlDocumentDesignEditorState();
}

class _HtmlDocumentDesignEditorState extends State<HtmlDocumentDesignEditor> {
  final source = TextEditingController();
  bool busy = true;
  String? message;
  bool hasError = false;
  @override
  void initState() {
    super.initState();
    run(() async {
      source.text = await widget.store.load();
    });
  }

  Future<void> run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      message = null;
      hasError = false;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        setState(() {
          message = '$e';
          hasError = true;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    source.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AdaptiveFormDialog(
        title: const Text('Company PDF design'),
        content: SingleChildScrollView(
          child: SizedBox(
            width: 850,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 12,
              children: [
                const Text(
                  'Edit HTML and CSS. Saved online separately for invoices, quotations, receipts, credit notes / returns and payslips. Authorized employees use the saved design with Print company design / Save as PDF. Designs change presentation only.',
                ),
                ExpansionTile(
                  title: const Text('Available placeholders'),
                  subtitle: const Text(
                    'Expand for all supported fields, including bank and customer details.',
                  ),
                  children: [
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: SelectableText(
                        'Use {{field}} anywhere in the HTML. There is no separate placeholder count limit; the entire design must fit within 100 KB. {{items}} and {{record.total}} are required. Empty or unavailable fields render blank. {{record.number}} uses the saved document number, including the invoice or quotation prefix configured in Company settings. Existing document numbers stay unchanged. The logo is included automatically; use {{company.logo}} to position it.',
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12),
                      child: SelectableText(
                        'Seal and signatures: set the images in Company profile → Logo, seal & signatures, and choose which document types carry each one. '
                        '{{company.signatures}} places the full block (accountant · seal · authorized signatory, with names). '
                        '{{company.seal}}, {{company.managerSignature}} and {{company.accountantSignature}} place single images; '
                        '{{company.managerSignatoryName}} and {{company.accountantSignatoryName}} print the names. '
                        'The …DataUrl fields give the raw image data for your own <img src="…"> tags. '
                        'If the design uses none of these, the full block is added at the end automatically. '
                        'They render blank on drafts and when an image is not set or not chosen for this document type. '
                        'Styling hooks: .document-signatures, .company-seal, .manager-signature, .accountant-signature.',
                      ),
                    ),
                    for (final group in htmlPlaceholderGroups.entries)
                      if ([
                        'Layout',
                        'Company and bank details',
                        'Seal and signatures',
                        'Customer details',
                        widget.store.section
                      ].contains(group.key))
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: SelectableText(
                              '${group.key} (${group.value.length}):\n${group.value.map((field) => '{{$field}}').join(', ')}',
                            ),
                          ),
                        ),
                  ],
                ),
                TextField(
                  inputFormatters: [AppInputFormatters.text],
                  controller: source,
                  enabled: !busy,
                  minLines: 12,
                  maxLines: 20,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: InputDecoration(
                    errorText: hasError ? message : null,
                    errorMaxLines: 4,
                    labelText: 'HTML / CSS source',
                    alignLabelWithHint: true,
                  ),
                ),
                if (busy) const AppActivityIndicator(),
                if (message != null && !hasError)
                  Semantics(liveRegion: true, child: Text(message!)),
                const Text(
                  'Preview downloads an HTML file. Open it in your browser, then use Print → Save as PDF. Scripts and external resources are blocked; inline CSS and embedded data images are supported.',
                ),
              ],
            ),
          ),
        ),
        actions: [
          LoadingButton.text(
            onPressed: busy
                ? null
                : () => run(() async {
                      final picked = await FilePicker.platform.pickFiles(
                        type: FileType.custom,
                        allowedExtensions: ['html', 'htm'],
                        withData: true,
                      );
                      if (picked == null) return;
                      final bytes = picked.files.single.bytes;
                      if (bytes == null || bytes.length > 100000) {
                        throw const FormatException(
                          'Choose an HTML file up to 100 KB.',
                        );
                      }
                      final imported = utf8.decode(bytes);
                      validateHtmlDocumentDesign(imported);
                      source.text = imported;
                    }),
            child: const Text('Import HTML'),
          ),
          LoadingButton.text(
            onPressed: busy
                ? null
                : () => source.text = widget.store.section == 'Payroll'
                    ? defaultPayslipHtmlDesign
                    : defaultHtmlDocumentDesign,
            child: const Text('Reset source'),
          ),
          LoadingButton.text(
            onPressed: busy
                ? null
                : () => run(() async {
                      validateHtmlDocumentDesign(source.text);
                      await downloadFile(
                        Uint8List.fromList(utf8.encode(source.text)),
                        filename: 'document-design.html',
                        mimeType: 'text/html',
                      );
                    }),
            child: const Text('Export design'),
          ),
          LoadingButton.text(
            onPressed: busy
                ? null
                : () => run(() async {
                      final html = await widget.preview(source.text);
                      await downloadFile(
                        Uint8List.fromList(utf8.encode(html)),
                        filename: 'document-preview.html',
                        mimeType: 'text/html',
                      );
                    }),
            child: const Text('Preview HTML'),
          ),
          LoadingButton(
            onPressed: busy
                ? null
                : () => run(() async {
                      await widget.store.save(source.text);
                      if (mounted) {
                        setState(() => message =
                            'Design saved in Supabase. All employees use this company design.');
                      }
                    }),
            child: const Text('Save design'),
          ),
          LoadingButton.text(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      );
}
