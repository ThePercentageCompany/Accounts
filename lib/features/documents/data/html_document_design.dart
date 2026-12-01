import 'dart:convert';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/documents/data/invoice_document.dart'
    show SignatureRule;

const htmlDocumentSections = [
  'Invoices',
  'Quotations',
  'Receipts',
  'CreditNotes',
  'Payroll'
];
const htmlDocumentLabels = {
  'Invoices': 'Invoice',
  'Quotations': 'Quotation',
  'Receipts': 'Receipt',
  'CreditNotes': 'Credit note / return',
  'Payroll': 'Payslip',
};

const defaultHtmlDocumentDesign = '''<style>
@page { size: A4; margin: 18mm; }
body { font: 14px Arial, sans-serif; color: #202124; margin: 32px; }
header { display:flex; justify-content:space-between; border-bottom:2px solid #1677ff; padding-bottom:20px; }
h1 { margin:0; font-size:28px; } h2 { font-size:18px; }
.details { display:flex; justify-content:space-between; margin:28px 0; }
table { border-collapse:collapse; width:100%; }
th, td { padding:12px; border-bottom:1px solid #ddd; text-align:right; }
th:first-child, td:first-child { text-align:left; }
th { background:#f4f6f8; } .totals { margin:24px 0 24px auto; width:300px; }
footer { border-top:1px solid #ddd; margin-top:32px; padding-top:16px; }
</style>
<header><div><h2>{{company.name}}</h2>{{company.address}}<br>TRN: {{company.trn}}<br>{{company.email}}<br>{{company.phone}}</div>
<div><h1>{{title}}</h1>{{record.number}}<br>{{record.status}}</div></header>
<div class="details"><div><b>Bill to</b><h2>{{customer.name}}</h2>{{customer.address}}<br>TRN: {{customer.trn}}<br>{{customer.email}}<br>{{customer.phone}}<br>Preferred currency: {{customer.preferredCurrency}}</div>
<div>Issue date: {{record.issueDate}}<br>Due / valid until: {{endDate}}<br>Currency: {{record.currency}}</div></div>
<table><thead><tr><th>Description</th><th>Quantity</th><th>Unit price</th><th>Discount</th><th>VAT %</th><th>Amount</th></tr></thead><tbody>{{items}}</tbody></table>
<div class="totals">Subtotal: {{record.subtotal}}<br>Discount: {{record.discount}}<br>VAT: {{record.taxAmount}}<h2>Total: {{record.currency}} {{record.total}}</h2></div>
{{company.signatures}}
<footer><b>Bank details</b><p>Bank: {{company.bankName}}<br>Account holder: {{company.accountHolder}}<br>Account number: {{company.accountNumber}}<br>IBAN: {{company.iban}}<br>SWIFT: {{company.swift}}</p><b>Notes</b><p>{{record.notes}}</p><b>Terms</b><p>{{record.paymentTerms}}</p></footer>''';

/// Mirrors defaultPayslipDesign in document-design.js.
const defaultPayslipHtmlDesign = '''<style>
@page { size:A4; margin:18mm } body { font:14px Arial,sans-serif; color:#202124 }
header { border-bottom:2px solid #1677ff; padding-bottom:16px } h1 { margin:8px 0 }
table { width:100%; border-collapse:collapse; margin-top:24px } th,td { padding:12px; border-bottom:1px solid #ddd; text-align:left } th:last-child,td:last-child { text-align:right }
.net { text-align:right; margin-top:24px; font-size:20px } footer { margin-top:32px }
</style><header><h2>{{company.name}}</h2>{{company.address}}<h1>{{title}}</h1>Pay period: {{record.month}}</header>
<h2>{{record.employeeName}}</h2>Employee code: {{record.employeeCode}}<br>Department: {{record.department}}<br>Designation: {{record.designation}}<br>Status: {{record.status}}<br>Currency: {{record.currency}}
<table><thead><tr><th>Component</th><th>Amount</th></tr></thead><tbody>{{items}}</tbody></table>
<div class="net">Net pay: {{record.currency}} {{record.total}}</div><footer>Paid date: {{record.paidDate}}<br>Payment reference: {{record.paymentReference}}</footer>
{{company.signatures}}''';

class HtmlDocumentDesignStore {
  HtmlDocumentDesignStore(this.api, this.companyId, this.section,
      {this.employee = false});
  final SaasApi api;
  final String companyId, section;
  final bool employee;
  int? _version;

  Future<String> load() async {
    final design =
        await api.documentDesign(companyId, section, employee: employee);
    _version = (design['version'] as num).toInt();
    return design['source'] as String;
  }

  Future<void> save(String source) async {
    validateHtmlDocumentDesign(source);
    if (employee) throw StateError('Only the company owner can save designs.');
    if (_version == null) await load();
    final saved =
        await api.saveDocumentDesign(companyId, section, source, _version!);
    _version = (saved['version'] as num).toInt();
  }
}

void validateHtmlDocumentDesign(String source) {
  if (source.trim().isEmpty || utf8.encode(source).length > 100000) {
    throw const FormatException('Use a non-empty HTML design up to 100 KB.');
  }
  final matches = RegExp(r'\{\{([^{}]+)\}\}').allMatches(source);
  for (final match in matches) {
    final token = match[1]!.trim();
    if (!const ['title', 'endDate', 'items'].contains(token) &&
        !RegExp(
          r'^(company|customer|record)\.[a-zA-Z][a-zA-Z0-9]*$',
        ).hasMatch(token)) {
      throw FormatException('Unknown placeholder: {{$token}}');
    }
  }
  if (!source.contains('{{items}}') || !source.contains('{{record.total}}')) {
    throw const FormatException(
      'Include {{items}} and {{record.total}} in the design.',
    );
  }
}

String renderHtmlDocument({
  required String source,
  required String section,
  required Map<String, dynamic> record,
  required Map<String, dynamic> company,
  required Map<String, dynamic> customer,
  required List<Map<String, dynamic>> items,
}) {
  validateHtmlDocumentDesign(source);
  String escape(Object? value) => const HtmlEscape().convert('${value ?? ''}');
  String money(Object? value) =>
      escape(value is num ? value.toStringAsFixed(2) : value);
  final rows = items
      .map(
        (item) => '<tr><td>${escape(item['description'])}</td>'
            '<td>${escape(item['quantity'])}</td><td>${money(item['unitPrice'])}</td>'
            '<td>${money(item['discount'])}</td><td>${escape(item['taxRate'])}</td>'
            '<td>${money(item['lineTotal'])}</td></tr>',
      )
      .join();
  final logoData = company['logoDataUrl'];
  final safeLogo = logoData is String &&
      RegExp(r'^data:image/(png|jpeg);base64,[A-Za-z0-9+/]+={0,2}$')
          .hasMatch(logoData);
  final logo = safeLogo
      ? '<img class="company-logo" src="$logoData" alt="${escape(company['name'])} logo" style="display:block;max-width:160px;max-height:80px;object-fit:contain;margin-bottom:12px">'
      : '';
  final hasLogoPlaceholder =
      RegExp(r'\{\{\s*company\.(logo|logoDataUrl)\s*\}\}').hasMatch(source);
  final signatures = _companySignatures(company, record, section, escape);
  final hasSignaturePlaceholder = RegExp(
    r'\{\{\s*company\.(seal|sealDataUrl|managerSignature|managerSignatureDataUrl|accountantSignature|accountantSignatureDataUrl|signatures)\s*\}\}',
  ).hasMatch(source);
  final content = (hasLogoPlaceholder ? '' : logo) +
      source.replaceAllMapped(RegExp(r'\{\{([^{}]+)\}\}'), (match) {
        final token = match[1]!.trim();
        if (token == 'company.logo') return logo;
        if (token == 'company.logoDataUrl') {
          return safeLogo ? escape(logoData) : '';
        }
        if (token == 'company.signatures') return signatures['block']!;
        if (token == 'company.seal') return signatures['seal']!;
        if (token == 'company.managerSignature') return signatures['manager']!;
        if (token == 'company.accountantSignature') {
          return signatures['accountant']!;
        }
        for (final (name, key) in const [
          ('seal', 'sealDataUrl'),
          ('manager', 'managerSignatureDataUrl'),
          ('accountant', 'accountantSignatureDataUrl'),
        ]) {
          if (token == 'company.$key') {
            return signatures[name]!.isEmpty ? '' : escape(company[key]);
          }
        }
        if (token == 'items') return rows;
        if (token == 'title') {
          return const {
                'Invoices': 'INVOICE',
                'Quotations': 'QUOTATION',
                'Receipts': 'PAYMENT RECEIPT',
                'CreditNotes': 'CREDIT NOTE / RETURN',
                'Payroll': 'PAYSLIP'
              }[section] ??
              section;
        }
        if (token == 'endDate') {
          return escape(
              record[section == 'Invoices' ? 'dueDate' : 'validUntil']);
        }
        final parts = token.split('.');
        final data = {
          'record': record,
          'company': {
            ...company,
            'trn': company['trn'] ?? company['taxNumber']
          },
          'customer': {
            ...customer,
            'trn': customer['trn'] ?? customer['taxNumber']
          },
        }[parts[0]]!;
        return money(data[parts[1]]);
      }) +
      (hasSignaturePlaceholder ? '' : signatures['block']!);
  // Designs are exported, never executed inside the signed-in application.
  // Block scripts, network requests, forms and embedded pages in the browser export.
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; img-src data:; font-src data:; base-uri \'none\'; form-action \'none\'">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '<title>${escape(record['number'] ?? section)}</title></head><body>$content</body></html>';
}

/// Mirrors companySignatures in document-design.js. Seal and signatures are
/// applied to issued documents only; drafts stay unsigned.
Map<String, String> _companySignatures(
  Map<String, dynamic> company,
  Map<String, dynamic> record,
  String section,
  String Function(Object?) escape,
) {
  const empty = {'seal': '', 'manager': '', 'accountant': '', 'block': ''};
  if ('${record['status'] ?? ''}'.toUpperCase() == 'DRAFT') return empty;
  final rule = SignatureRule.of(company['documentSignatureRules'], section);
  final safe = RegExp(r'^data:image/(png|jpeg);base64,[A-Za-z0-9+/]+={0,2}$');
  String image(Object? data, String cls, String alt, String style) =>
      data is String && safe.hasMatch(data)
          ? '<img class="$cls" src="$data" alt="${escape(alt)}" style="$style">'
          : '';
  const signStyle =
      'display:block;max-width:180px;max-height:70px;object-fit:contain;margin:0 auto';
  final seal = !rule.seal
      ? ''
      : image(
          company['sealDataUrl'],
          'company-seal',
          '${company['name'] ?? ''} seal',
          'display:block;max-width:120px;max-height:120px;object-fit:contain;margin:0 auto;opacity:.9');
  final manager = !rule.manager
      ? ''
      : image(company['managerSignatureDataUrl'], 'manager-signature',
          'Manager signature', signStyle);
  final accountant = !rule.accountant
      ? ''
      : image(company['accountantSignatureDataUrl'], 'accountant-signature',
          'Accountant signature', signStyle);
  String cell(String img, String label, Object? name) {
    if (img.isEmpty) return '';
    final signer = '${name ?? ''}'.isEmpty ? '' : '${escape(name)}<br>';
    return '<div style="flex:1;min-width:160px;text-align:center">$img<div style="border-top:1px solid #999;margin-top:6px;padding-top:4px;font-size:12px">$signer$label</div></div>';
  }

  final cells = [
    cell(accountant, 'Accountant', company['accountantSignatoryName']),
    seal.isEmpty
        ? ''
        : '<div style="flex:1;min-width:140px;text-align:center">$seal<div style="font-size:12px;padding-top:4px">Company seal</div></div>',
    cell(manager, 'Authorized signatory', company['managerSignatoryName']),
  ].join();
  return {
    'seal': seal,
    'manager': manager,
    'accountant': accountant,
    'block': cells.isEmpty
        ? ''
        : '<div class="document-signatures" style="display:flex;justify-content:space-between;align-items:flex-end;gap:24px;margin-top:40px;page-break-inside:avoid">$cells</div>',
  };
}

Future<String> savedRecordHtml(
        SaasApi api, String companyId, String section, String recordId,
        {bool employee = false}) =>
    api.recordHtml(companyId, section, recordId, employee: employee);
