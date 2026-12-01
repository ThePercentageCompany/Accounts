import 'package:flutter/material.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/core/widgets/appearance_selector.dart';
import 'package:tpc_invoice/features/documents/data/html_document_design.dart';
import 'package:tpc_invoice/features/documents/presentation/html_document_design_editor.dart';

class SystemSettingsPanel extends StatelessWidget {
  const SystemSettingsPanel({
    super.key,
    required this.api,
    required this.companyId,
  });
  final SaasApi api;
  final String companyId;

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
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Card(
          child: ExpansionTile(
            key: const PageStorageKey('system-settings-expansion'),
            expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
            initiallyExpanded: true,
            leading: const Icon(Icons.settings_outlined),
            title: const Text('System settings'),
            subtitle: const Text('Appearance and document designs'),
            children: [
              const ListTile(
                leading: Icon(Icons.palette_outlined),
                title: Text('Appearance'),
                subtitle: Text('Light, dark or system theme'),
                trailing: AppearanceSelector(),
              ),
              for (final section in htmlDocumentSections)
                ListTile(
                  leading: const Icon(Icons.code),
                  title: Text(
                    '${htmlDocumentLabels[section]} design',
                  ),
                  subtitle: const Text(
                    'Edit, import, preview and update HTML / CSS',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => editDesign(context, section),
                ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Text(
                  'Document designs are saved online for the company and used in every session and authorized employee login. Appearance is saved on this device. Preview uses the first saved document.',
                ),
              ),
            ],
          ),
        ),
      );
}
