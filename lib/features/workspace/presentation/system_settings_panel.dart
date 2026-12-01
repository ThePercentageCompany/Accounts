import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/documents/data/html_document_design.dart';
import 'package:tpc_invoice/features/documents/presentation/html_document_design_editor.dart';
import 'package:tpc_invoice/features/workspace/presentation/settings_page.dart';

/// Company HTML document designs, one tile per document type.
class DocumentDesignSettings extends StatelessWidget {
  const DocumentDesignSettings({
    super.key,
    required this.api,
    required this.companyId,
  });
  final SaasApi api;
  final String companyId;

  static const _icons = {
    'Invoices': Icons.receipt_long_outlined,
    'Quotations': Icons.request_quote_outlined,
    'Receipts': Icons.payments_outlined,
    'CreditNotes': Icons.assignment_return_outlined,
    'Payroll': Icons.badge_outlined,
  };

  void editDesign(BuildContext context, String section) {
    showDialog<void>(
      context: context,
      builder: (_) => HtmlDocumentDesignEditor(
        store: HtmlDocumentDesignStore(api, companyId, section),
        preview: (source) async {
          final records = (await api.records(companyId, section,
              force: true))['records'] as List;
          if (records.isEmpty) {
            throw const SaasApiException(
              'NO_PREVIEW_RECORD',
              'Save a document of this type first to preview its design. You can save the design now.',
            );
          }
          // Prefer an issued document so the preview shows the seal and
          // signatures; drafts are always rendered unsigned.
          final issued = records.cast<Map>().where((r) =>
              '${r['status'] ?? ''}'.toUpperCase() != 'DRAFT' &&
              !'${r['recordId']}'.startsWith('local_'));
          final sample = issued.isNotEmpty ? issued.first : records.first;
          return api.recordHtml(
            companyId,
            section,
            sample['recordId'],
            source: source,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final columns = MediaQuery.sizeOf(context).width >= 760 ? 2 : 1;
    final tiles = [
      for (final section in htmlDocumentSections)
        Material(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => editDesign(context, section),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
              child: Row(
                children: [
                  Icon(_icons[section] ?? Icons.description_outlined,
                      color: scheme.primary),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('${htmlDocumentLabels[section]}',
                            style: theme.textTheme.bodyLarge),
                        Text('HTML / CSS design',
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant)),
                      ],
                    ),
                  ),
                  const Icon(Icons.chevron_right),
                ],
              ),
            ),
          ),
        ),
    ];
    return SettingsSection(
      icon: Icons.design_services_outlined,
      title: 'Document designs',
      description:
          'Saved online and used by everyone in the company for Download and Print.',
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width =
                  (constraints.maxWidth - (columns - 1) * 12) / columns;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final tile in tiles) SizedBox(width: width, child: tile),
                ],
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Text(
            'Edit, import and preview each design. Preview uses an issued document so the seal and signatures show.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
