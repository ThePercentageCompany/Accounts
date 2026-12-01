import 'dart:typed_data';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/documents/data/invoice_document.dart';
import 'package:invoice_kit/invoice_kit.dart' as kit;

/// Builds PDF bytes on the device from cached/local-first workspace records.
Future<Uint8List> sharedRecordPdf(
  SaasApi api,
  String companyId,
  String section,
  String recordId, {
  bool employee = false,
}) async {
  const titles = {
    'Invoices': 'Invoice',
    'Quotations': 'Quotation',
    'CreditNotes': 'Credit note',
    'Receipts': 'Payment receipt',
    'Payroll': 'Payslip',
    'Assets': 'Asset record',
  };
  if (!titles.containsKey(section)) {
    throw const SaasApiException(
      'DOCUMENT_TYPE',
      'This record has no PDF template.',
    );
  }
  Future<List<Map<String, dynamic>>> rows(String table) async =>
      ((await api.records(companyId, table, employee: employee))['records']
              as List)
          .map((r) => Map<String, dynamic>.from(r as Map))
          .toList();
  Map<String, dynamic> find(List<Map<String, dynamic>> rows, String id) =>
      rows.firstWhere(
        (row) => row['recordId'] == id,
        orElse: () => throw const SaasApiException(
          'RECORD_UNAVAILABLE',
          'A document record is unavailable. Refresh and retry.',
        ),
      );
  // Cash sales carry an optional walk-in name instead of a customer account.
  String cashPartyName(Map<String, dynamic> record) {
    final name = '${record['cashCustomerName'] ?? ''}'.trim();
    return name.isEmpty ? 'Cash Customer' : 'Cash Customer - $name';
  }

  final record = find(await rows(section), recordId);
  Future<List<Map<String, dynamic>>> references(String table) async =>
      ((await api.editorReferences(companyId, table, section,
              employee: employee))['records'] as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList();
  final profile = find(await references('CompanyProfile'), 'company');
  Map<String, dynamic>? party;
  if ('${record['customerId'] ?? ''}'.isNotEmpty) {
    party = find(await references('Customers'), record['customerId']);
  } else if (const ['Invoices', 'Quotations', 'CreditNotes', 'Receipts']
      .contains(section)) {
    party = {'name': cashPartyName(record)};
  }
  if (section == 'Payroll') {
    final employees = (employee
            ? await references('Employees')
            : ((await api.employees(companyId))['employees'] as List))
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    party = find(employees, record['employeeId']);
  }
  final itemTable = switch (section) {
    'Invoices' => 'InvoiceItems',
    'Quotations' => 'QuotationItems',
    'CreditNotes' => 'CreditNoteItems',
    _ => null,
  };
  final parentKey = section == 'Invoices'
      ? 'invoiceId'
      : section == 'Quotations'
          ? 'quotationId'
          : 'creditNoteId';
  final items = record['items'] is List &&
          const ['Invoices', 'Quotations'].contains(section)
      ? (record['items'] as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList()
      : itemTable == null
          ? <Map<String, dynamic>>[]
          : (await rows(itemTable))
              .where(
                (r) => r[parentKey] == recordId,
              )
              .toList()
    ..sort(
      (a, b) => (num.tryParse('${a['lineNumber']}') ?? 0).compareTo(
        num.tryParse('${b['lineNumber']}') ?? 0,
      ),
    );
  Uint8List? logo;
  if ('${profile['logoDocumentId'] ?? ''}'.isNotEmpty) {
    logo = await api.document(companyId, profile['logoDocumentId'],
        employee: employee);
  }
  // A seal or signature that cannot be loaded leaves the document unsigned
  // instead of blocking the PDF; the logo keeps its strict behaviour.
  Future<Uint8List?> brandImage(String field) async {
    final id = '${profile[field] ?? ''}';
    if (id.isEmpty) return null;
    try {
      return await api.document(companyId, id, employee: employee);
    } catch (_) {
      return null;
    }
  }

  // Per document type choice from Company settings (seal / manager / accountant).
  final rule = SignatureRule.of(profile['documentSignatureRules'], section);
  final signatures = DocumentSignatures(
    seal: rule.seal ? await brandImage('sealDocumentId') : null,
    manager:
        rule.manager ? await brandImage('managerSignatureDocumentId') : null,
    accountant: rule.accountant
        ? await brandImage('accountantSignatureDocumentId')
        : null,
    managerName: '${profile['managerSignatoryName'] ?? ''}',
    accountantName: '${profile['accountantSignatoryName'] ?? ''}',
  );
  final signed = !signatures.isEmpty &&
      '${record['status'] ?? ''}'.toUpperCase() != 'DRAFT' &&
      record['syncStatus'] != 'PENDING' &&
      record['syncStatus'] != 'FAILED';
  if (const ['Invoices', 'Quotations'].contains(section)) {
    return kit.InvoiceGenerator.generate(
        data: documentData(
            quotation: section == 'Quotations',
            record: record,
            company: profile,
            customer: party ?? {},
            items: items,
            estimate: record['syncStatus'] == 'PENDING' ||
                record['syncStatus'] == 'FAILED'),
        template: BusinessDocumentTemplate(
            logo: logo, signatures: signed ? signatures : null));
  }
  if (section == 'CreditNotes') {
    final invoice = find(await rows('Invoices'), record['invoiceId']);
    return kit.InvoiceGenerator.generate(
      data: documentData(
        quotation: false,
        creditNote: true,
        record: {
          ...record,
          'issueDate': record['date'],
          'notes':
              'Credit for invoice ${invoice['number']}. ${record['reason']}',
          'paymentTerms':
              'Refund: ${record['refundAmount']} ${record['currency']} ${record['refundAccount']}',
        },
        company: profile,
        customer: party ?? {},
        items: items,
      ),
      template: BusinessDocumentTemplate(
          logo: logo, signatures: signed ? signatures : null),
    );
  }
  final doc = pw.Document();
  String text(Object? value) {
    final result = '${value ?? ''}';
    // The built-in PDF fonts cannot safely render every script. Fail visibly
    // instead of publishing a document with silently missing glyphs.
    if (result.runes.any((r) => r > 126)) {
      throw const SaasApiException(
        'PDF_FONT_UNSUPPORTED',
        'Automatic PDFs currently support English text. Upload a prepared PDF for other scripts.',
      );
    }
    return result;
  }

  String money(Object? value) =>
      value is num ? value.toStringAsFixed(2) : text(value);
  const labels = {
    'issueDate': 'Issue date',
    'dueDate': 'Due date',
    'validUntil': 'Valid until',
    'paymentDate': 'Payment date',
    'paymentAccount': 'Payment account',
    'reference': 'Reference',
    'month': 'Salary month',
    'paidDate': 'Paid date',
    'assetCode': 'Asset code',
    'name': 'Name',
    'purchaseDate': 'Purchase date',
    'category': 'Category',
    'serialNumber': 'Serial number',
    'location': 'Location',
    'depreciationMethod': 'Depreciation method',
    'usefulLife': 'Useful life (years)',
    'disposalDate': 'Disposal date',
    'voidDate': 'Void date',
    'voidReason': 'Void reason',
    'reversalDate': 'Reversal date',
    'reversalReason': 'Reversal reason',
    'bonusNotes': 'Bonus notes',
    'deductionNotes': 'Deduction notes',
  };
  const amounts = {
    'subtotal': 'Subtotal',
    'discount': 'Discount',
    'taxAmount': 'Tax',
    'total': 'Total',
    'paidAmount': 'Paid',
    'balance': 'Balance due',
    'amount': 'Received amount',
    'basicSalary': 'Basic salary',
    'allowances': 'Allowances',
    'overtimeAmount': 'Overtime',
    'bonus': 'Bonus',
    'grossSalary': 'Gross salary',
    'deductions': 'Deductions',
    'netSalary': 'Net salary',
    'cost': 'Acquisition cost',
    'residualValue': 'Residual value',
    'accumulatedDepreciation': 'Accumulated depreciation',
    'netBookValue': 'Net book value',
    'disposalProceeds': 'Disposal proceeds',
  };
  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(36),
      footer: (context) => pw.Text(
        '${text(profile['name'])} | ${context.pageNumber} / ${context.pagesCount}',
        style: const pw.TextStyle(fontSize: 8),
      ),
      build: (context) => [
        if (logo != null)
          pw.Image(
            pw.MemoryImage(logo),
            width: 120,
            height: 60,
            fit: pw.BoxFit.contain,
          ),
        pw.Text(
          text(profile['name']),
          style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold),
        ),
        for (final key in ['address', 'email', 'phone', 'taxNumber'])
          if (text(profile[key]).isNotEmpty)
            pw.Text(
              '${key == 'taxNumber' ? 'Tax number: ' : ''}${text(profile[key])}',
            ),
        pw.SizedBox(height: 20),
        pw.Text(
          '${titles[section]} - ${text(record['status'])}',
          style: const pw.TextStyle(fontSize: 18),
        ),
        pw.Text(
          text(record['number']).isEmpty
              ? 'Record: $recordId'
              : text(record['number']),
          style: pw.TextStyle(
            fontSize: text(record['number']).isEmpty ? 10 : 13,
            fontWeight: text(record['number']).isEmpty
                ? pw.FontWeight.normal
                : pw.FontWeight.bold,
          ),
        ),
        pw.Text('Currency: ${text(record['currency'] ?? profile['currency'])}'),
        if (party != null) ...[
          pw.SizedBox(height: 12),
          pw.Text(
            text(party['name'] ?? party['fullName']),
            style: pw.TextStyle(fontWeight: pw.FontWeight.bold),
          ),
          if (section != 'Payroll') ...[
            pw.Text(text(party['address'])),
            pw.Text('Tax number: ${text(party['taxNumber'])}'),
          ],
        ],
        pw.SizedBox(height: 12),
        for (final entry in labels.entries)
          if (text(record[entry.key]).isNotEmpty)
            pw.Text('${entry.value}: ${text(record[entry.key])}'),
        if (items.isNotEmpty) ...[
          pw.SizedBox(height: 16),
          pw.TableHelper.fromTextArray(
            headers: [
              'Description',
              'Qty',
              'Unit price',
              'Discount',
              'Tax',
              'Total',
            ],
            data: [
              for (final item in items)
                [
                  text(item['description']),
                  text(item['quantity']),
                  money(item['unitPrice']),
                  money(item['discount']),
                  money(item['taxAmount']),
                  money(item['lineTotal']),
                ],
            ],
            cellStyle: const pw.TextStyle(fontSize: 9),
            headerStyle: pw.TextStyle(
              fontSize: 9,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
        ],
        pw.SizedBox(height: 16),
        for (final entry in amounts.entries)
          if (record[entry.key] != null && text(record[entry.key]).isNotEmpty)
            pw.Text('${entry.value}: ${money(record[entry.key])}'),
        for (final key in ['notes', 'paymentTerms'])
          if (text(record[key]).isNotEmpty)
            pw.Padding(
              padding: const pw.EdgeInsets.only(top: 12),
              child: pw.Text(text(record[key])),
            ),
        if (signed) signatures.build(),
        pw.SizedBox(height: 16),
        pw.Text(
          'Saved record version ${record['recordVersion']}. Generated ${DateTime.now().toUtc().toIso8601String()}.',
          style: const pw.TextStyle(fontSize: 8),
        ),
      ],
    ),
  );
  return doc.save();
}
