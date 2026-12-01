import test from 'node:test';
import assert from 'node:assert/strict';
import { defaultDesign, defaultPayslipDesign, renderDocumentHtml, validateDesign, companyDesign, snapshotHtml, documentTables } from '../../_shared/domain/document-design.js';

test('HTML keeps company CSS and embeds escaped document values and saved totals', () => {
  const source = '<style>@page{size:A5}h1{color:purple}</style><h1>{{title}}</h1>{{company.trn}}{{customer.name}}<table>{{items}}</table>{{record.total}}';
  const html = renderDocumentHtml(source, 'Invoices', { total: 123.45 }, { taxNumber: 'TRN123' },
    { name: '<script>alert(1)</script>' }, [{ description: 'A&B', quantity: 1, unitPrice: 100, discount: 0, taxRate: 5, lineTotal: 105 }]);
  assert.ok(html.includes('<style>@page{size:A5}h1{color:purple}</style>'));
  assert.ok(html.includes('INVOICE')); assert.ok(html.includes('123.45'));
  assert.ok(html.includes('TRN123')); assert.ok(html.includes('A&amp;B'));
  assert.ok(html.includes('&lt;script&gt;')); assert.ok(html.includes("default-src 'none'"));
  assert.ok(renderDocumentHtml(source, 'Quotations', {}, {}, {}, []).includes('QUOTATION'));
});

test('all document designs embed logos and saved custom designs can position them', () => {
  const company={name:'Company & Co',logoDataUrl:'data:image/png;base64,iVBORw=='};
  const source='{{title}}{{items}}{{record.total}}';
  for(const section of ['Invoices','Quotations','CreditNotes','Payroll','Receipts']) {
    const html=renderDocumentHtml(source,section,{total:1},company,{},[]);
    assert.ok(html.includes('src="data:image/png;base64,iVBORw=="'));
    assert.ok(html.includes('Company &amp; Co logo'));
    assert.ok(html.includes('img-src data:'));
    const placed=renderDocumentHtml('<header>{{company.logo}}</header>'+source,section,{},company,{},[]);
    assert.equal((placed.match(/class="company-logo"/g)||[]).length,1);
    assert.ok(placed.includes('<header><img'));
  }
  for(const value of ['https://external.test/logo.png','data:image/svg+xml;base64,AAAA','data:image/png;base64,AAAA" onerror="alert(1)']) {
    const html=renderDocumentHtml(source,'Invoices',{}, {logoDataUrl:value},{},[]);
    assert.ok(!html.includes('<img'));
  }
});

test('issued documents are auto sealed and signed; drafts and custom placement are respected', () => {
  const img='data:image/png;base64,iVBORw==';
  const company={name:'Co',sealDataUrl:img,managerSignatureDataUrl:img,accountantSignatureDataUrl:img,
    managerSignatoryName:'M <Boss>',accountantSignatoryName:'A. Count'};
  const source='{{title}}{{items}}{{record.total}}';
  for(const section of ['Invoices','Quotations','CreditNotes','Payroll','Receipts']) {
    const html=renderDocumentHtml(source,section,{status:'ISSUED',total:1},company,{},[]);
    assert.equal((html.match(/class="document-signatures"/g)||[]).length,1);
    for(const cls of ['company-seal','manager-signature','accountant-signature'])assert.ok(html.includes(`class="${cls}"`));
    assert.ok(html.includes('M &lt;Boss&gt;')); assert.ok(html.includes('A. Count'));
  }
  assert.ok(!renderDocumentHtml(source,'Invoices',{status:'DRAFT'},company,{},[]).includes('<img class="company-seal"'));
  const placed=renderDocumentHtml('<aside>{{company.seal}}</aside>'+source,'Invoices',{status:'PAID'},company,{},[]);
  assert.ok(placed.includes('<aside><img class="company-seal"'));
  assert.ok(!placed.includes('document-signatures'));
  const partial=renderDocumentHtml(source,'Invoices',{},{sealDataUrl:img},{},[]);
  assert.ok(partial.includes('company-seal')&&!partial.includes('manager-signature'));
  assert.ok(!renderDocumentHtml(source,'Invoices',{},{sealDataUrl:'https://x.test/s.png'},{},[]).includes('<img'));
});

test('default designs position the signature block once, before the footer on invoices', () => {
  const img='data:image/png;base64,iVBORw==';
  const company={sealDataUrl:img,managerSignatureDataUrl:img};
  for(const [section,source] of [['Invoices',defaultDesign],['Payroll',defaultPayslipDesign]]) {
    assert.ok(source.includes('{{company.signatures}}'));
    validateDesign(source);
    const html=renderDocumentHtml(source,section,{status:'PAID'},company,{},[]);
    assert.equal((html.match(/class="document-signatures"/g)||[]).length,1);
  }
  const invoice=renderDocumentHtml(defaultDesign,'Invoices',{status:'ISSUED'},company,{},[]);
  assert.ok(invoice.indexOf('document-signatures')<invoice.indexOf('<footer>'));
});

test('per document type rules choose seal, manager and accountant signatures', () => {
  const img='data:image/png;base64,iVBORw==';
  const base={sealDataUrl:img,managerSignatureDataUrl:img,accountantSignatureDataUrl:img};
  const source='{{title}}{{items}}{{record.total}}';
  const render=(rules,section)=>renderDocumentHtml(source,section,{status:'ISSUED'},{...base,documentSignatureRules:rules},{},[]);
  const invoice=render('Invoices:SM;Receipts:SA;Quotations:','Invoices');
  assert.ok(invoice.includes('company-seal')&&invoice.includes('manager-signature')&&!invoice.includes('accountant-signature'));
  const receipt=render('Invoices:SM;Receipts:SA;Quotations:','Receipts');
  assert.ok(receipt.includes('company-seal')&&!receipt.includes('manager-signature')&&receipt.includes('accountant-signature'));
  assert.ok(!render('Invoices:SM;Receipts:SA;Quotations:','Quotations').includes('document-signatures'));
  // Types without a saved choice keep everything that is set.
  const payslip=render('Invoices:S','Payroll');
  for(const cls of ['company-seal','manager-signature','accountant-signature'])assert.ok(payslip.includes(cls));
});

test('payslip design renders only the selected payroll and employee with authoritative net pay', () => {
  const rows={CompanyProfile:[{recordId:'company',name:'Business',currency:'AED'}],
    Employees:[{recordId:'employee',fullName:'Aisha',employeeCode:'EMP-1',department:'Sales'},
      {recordId:'other',fullName:'Another employee'}],
    Payroll:[{recordId:'payroll',employeeId:'employee',month:'2026-10',basicSalary:5000,
      allowances:500,overtimeAmount:200,bonus:100,grossSalary:5800,deductions:300,netSalary:5500,
      bonusNotes:'Performance <award>',deductionNotes:'Advance repayment'}]};
  assert.equal(companyDesign({},'Payroll').source,defaultPayslipDesign);
  validateDesign(defaultPayslipDesign);
  assert.deepEqual(documentTables('Payroll'),['Payroll','Employees','CompanyProfile']);
  const html=snapshotHtml(defaultPayslipDesign,'Payroll','payroll',rows);
  for(const value of ['PAYSLIP','Aisha','EMP-1','Sales','2026-10','5500.00','5800.00','300.00','AED'])assert.ok(html.includes(value));
  assert.ok(!html.includes('Another employee'));
  assert.ok(html.includes('Performance &lt;award&gt;'));
  assert.ok(html.includes('Advance repayment'));
  assert.throws(()=>snapshotHtml(defaultPayslipDesign,'Payroll','missing',rows),e=>e.code==='RECORD_UNAVAILABLE');
});

test('receipt and credit note / return designs render their own authoritative data', () => {
  const rows = {
    CompanyProfile:[{recordId:'company',name:'Company'}],Customers:[{recordId:'customer',name:'Customer'}],
    Invoices:[{recordId:'invoice',number:'INV-1',customerId:'customer'}],
    Receipts:[{recordId:'receipt',customerId:'customer',amount:105,paymentDate:'2026-10-17',currency:'AED'}],
    ReceiptAllocations:[{receiptId:'receipt',invoiceId:'invoice',amount:105}],
    CreditNotes:[{recordId:'credit',invoiceId:'invoice',date:'2026-10-17',total:52.5,reason:'Returned goods'}],
    CreditNoteItems:[{creditNoteId:'credit',description:'Returned product',quantity:1,lineTotal:52.5},
      {creditNoteId:'other',description:'Unrelated product'}],
  };
  const source='{{title}} {{record.issueDate}} {{record.notes}} {{items}} {{record.total}} {{customer.name}}';
  const receipt=snapshotHtml(source,'Receipts','receipt',rows);
  assert.ok(receipt.includes('PAYMENT RECEIPT'));
  assert.ok(receipt.includes('105.00')&&receipt.includes('2026-10-17')&&receipt.includes('Payment for invoice INV-1'));
  const credit=snapshotHtml(source,'CreditNotes','credit',rows);
  assert.ok(credit.includes('CREDIT NOTE / RETURN')&&credit.includes('Returned goods')&&credit.includes('Customer'));
  assert.ok(credit.includes('52.50')&&credit.includes('Returned product')&&!credit.includes('Unrelated product'));
  for(const section of ['Receipts','CreditNotes']) {
    assert.equal(companyDesign({},section).version,0);
    assert.ok(documentTables(section).includes('Invoices'));
    const saved={source,version:1};
    assert.deepEqual(companyDesign({documentDesigns:{[section]:saved}},section),saved);
  }
});

test('designs are separate for invoices and quotations and malformed sources are rejected', () => {
  assert.equal(companyDesign({}, 'Invoices').source, defaultDesign);
  const design = { source: defaultDesign + '<p>Company design</p>', version: 3 };
  assert.deepEqual(companyDesign({ documentDesigns: { Invoices: design } }, 'Invoices'), design);
  assert.equal(companyDesign({ documentDesigns: { Invoices: design } }, 'Quotations').version, 0);
  for (const source of ['', 'No placeholders', '{{items}}{{record.total}}{{unknown}}', 'x'.repeat(100001), null]) {
    assert.throws(() => validateDesign(source), e => e.code === 'INVALID_DOCUMENT_DESIGN');
  }
  assert.throws(() => companyDesign({}, 'Customers'));
});


test('saved bank and customer fields render with configured document numbers', () => {
  const company = { recordId: 'company', name: 'Business', bankName: 'Bank & Co',
    accountHolder: 'Business owner', accountNumber: '001234', iban: 'AE00123',
    swift: 'BANKAE', invoicePrefix: 'TPC', quotationPrefix: 'OFFER', phone: 'company-phone' };
  const customer = { recordId: 'customer', name: 'Buyer', email: 'buyer@example.com',
    phone: 'customer-phone', address: 'Dubai', taxNumber: 'TRN001', preferredCurrency: 'AED' };
  for (const section of ['Invoices', 'Quotations']) {
    const number = section === 'Invoices' ? 'TPC-2026-000001' : 'OFFER-2026-000001';
    const rows = { CompanyProfile: [company], Customers: [customer],
      [section]: [{recordId:'document', customerId:'customer', number, total:105}],
      [section === 'Invoices' ? 'InvoiceItems' : 'QuotationItems']: [] };
    const html = snapshotHtml(defaultDesign, section, 'document', rows);
    for (const value of [number, 'Bank &amp; Co', 'Business owner', '001234', 'AE00123',
      'BANKAE', 'company-phone', 'buyer@example.com', 'customer-phone', 'Dubai', 'TRN001', 'AED']) {
      assert.ok(html.includes(value), value);
    }
    const custom = '{{items}}{{record.total}}{{company.invoicePrefix}}/{{company.quotationPrefix}}/{{customer.recordId}}';
    assert.ok(snapshotHtml(custom, section, 'document', rows).includes('TPC/OFFER/customer'));
  }
});
