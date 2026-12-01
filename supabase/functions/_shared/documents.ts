// deno-lint-ignore-file no-explicit-any
import { challenge, digest } from './domain/crypto.js';
import { requireThat } from './domain/errors.js';
import { databaseError } from './workspace.ts';
import { Buffer } from 'node:buffer';

// Company branding images: profile field holding the document id → the
// data-URL field the HTML renderer reads.
export const brandingImages:Record<string,string>={
  logoDocumentId:'logoDataUrl',
  sealDocumentId:'sealDataUrl',
  managerSignatureDocumentId:'managerSignatureDataUrl',
  accountantSignatureDocumentId:'accountantSignatureDataUrl',
};
const brandingImage=(doc:any)=>doc&&doc.status!=='DELETED'&&doc.relatedSection==='CompanyProfile'&&
  doc.relatedRecordId==='company'&&['image/png','image/jpeg'].includes(doc.mimeType);

export async function embedCompanyLogo(ctx:any,rows:any) {
  const profile=rows.CompanyProfile?.find((r:any)=>r.recordId==='company'&&!r.isDeleted);
  if(!profile)return;
  for(const [field,target] of Object.entries(brandingImages)) {
    if(!profile[field])continue;
    const doc=ctx.company.configuration.documents?.[profile[field]];
    if(field==='logoDocumentId')requireThat(brandingImage(doc),
      409,'LOGO_UNAVAILABLE','The company logo is unavailable. Upload it again in Company profile.');
    // A missing seal or signature leaves the document unsigned rather than
    // blocking every export; the owner sees it unset in Company settings.
    else if(!brandingImage(doc))continue;
    const {data,error}=await ctx.db.storage.from('company-documents').download(doc.path);
    if(error)databaseError(error);
    profile[target]=`data:${doc.mimeType};base64,${Buffer.from(await data.arrayBuffer()).toString('base64')}`;
  }
}

export async function authorizeDocumentDownload(ctx:any,doc:any) {
  // The selected company logo, seal and signatures are shared branding for all
  // verified members, even when they cannot open the company settings section.
  if(doc.relatedSection==='CompanyProfile'&&doc.relatedRecordId==='company'&&
    ['image/png','image/jpeg'].includes(doc.mimeType)) {
    const rows=await ctx.records.read(ctx.company.id,['CompanyProfile']);
    const profile=rows.CompanyProfile.find((r:any)=>r.recordId==='company'&&!r.isDeleted);
    if(profile&&Object.keys(brandingImages).some(field=>profile[field]===doc.documentId))return;
  }
  await authorizeDocument(ctx,doc.relatedSection,doc.relatedRecordId);
}

const sections=['Tasks','CompanyProfile','Invoices','CreditNotes','Receipts','Quotations','Income','Expenses','Employees','Payroll','Payslips','Assets'];
export async function authorizeDocument(ctx:any,section:string,id:string,write=false) {
  requireThat(sections.includes(section),400,'INVALID_DOCUMENT','Unsupported document section.');
  // Attaching a file does not grant edit access to the underlying record.
  // Staff may upload wherever they can already view the parent record.
  const rows=await ctx.read(section);
  requireThat(rows.some((r:any)=>r.recordId===id && !r.isDeleted),403,'DOCUMENT_FORBIDDEN','Document record is unavailable.');
}
export async function uploadDocument(ctx:any,input:any,key:string) {
  requireThat(input && Object.keys(input).every(k=>['name','mimeType','section','relatedRecordId','data'].includes(k)) &&
    typeof input.name==='string'&&input.name.length>0&&input.name.length<=200 &&
    ['application/pdf','image/png','image/jpeg','text/html'].includes(input.mimeType)&&typeof input.data==='string' &&
    /^[A-Za-z0-9_-]{16,128}$/.test(key),400,'INVALID_DOCUMENT','Use a supported document and stable operation key.');
  await authorizeDocument(ctx,input.section,input.relatedRecordId,true);
  let bytes:Uint8Array;try{bytes=Uint8Array.from(atob(input.data),c=>c.charCodeAt(0));}catch{throw new Error('INVALID_DOCUMENT_BYTES');}
  requireThat(bytes.length>0&&bytes.length<=6291456,400,'DOCUMENT_SIZE','Documents must be between 1 byte and 6 MiB.');
  const signature=input.mimeType==='application/pdf'?new TextDecoder().decode(bytes.slice(0,5))==='%PDF-':input.mimeType==='image/png'?bytes[0]===137&&bytes[1]===80:input.mimeType==='image/jpeg'?bytes[0]===255&&bytes[1]===216:true;
  requireThat(signature,400,'DOCUMENT_TYPE','Document contents do not match the file type.');
  const id=challenge(`document:${ctx.company.id}:${key}`),path=`${ctx.company.id}/${id}`;
  const fingerprint=digest(JSON.stringify({name:input.name,mimeType:input.mimeType,section:input.section,relatedRecordId:input.relatedRecordId,data:input.data}));
  const state=(await ctx.registry.read()).state,old=state.companies[ctx.company.id].documents?.[id];
  if(old){requireThat(old.fingerprint===fingerprint,409,'IDEMPOTENCY_CONFLICT','This upload key was used for another document.');return {documentId:id,replayed:true};}
  const {error}=await ctx.db.storage.from('company-documents').upload(path,bytes,{contentType:input.mimeType,upsert:false});
  if(error){
    const {data:existing,error:de}=await ctx.db.storage.from('company-documents').download(path);
    if(de)databaseError(error);
    const saved=new Uint8Array(await existing.arrayBuffer());
    requireThat(saved.length===bytes.length&&saved.every((v,i)=>v===bytes[i]),409,'IDEMPOTENCY_CONFLICT','Stored upload differs.');
  }
  const descriptor={documentId:id,path,name:input.name,mimeType:input.mimeType,byteLength:bytes.length,
    relatedSection:input.section,relatedRecordId:input.relatedRecordId,fingerprint,status:'READY',
    uploadedBy:ctx.user.id,uploadedByEmployeeId:ctx.member.employee_id};
  await ctx.registry.transact((next:any)=>{next.companies[ctx.company.id].documents??={};next.companies[ctx.company.id].documents[id]=descriptor;});
  const rows=(await ctx.records.read(ctx.company.id,['DocumentRegistry'])).DocumentRegistry;
  await ctx.records.write(ctx.company.id,'DocumentRegistry',Math.max(1,...rows.map((r:any)=>r._row))+1,
    {recordId:id,companyId:ctx.company.id,recordVersion:1,createdBy:ctx.user.id,updatedBy:ctx.user.id,createdAt:Date.now(),updatedAt:Date.now(),
      kind:input.section,name:input.name,mimeType:input.mimeType,byteLength:bytes.length,relatedSection:input.section,
      relatedRecordId:input.relatedRecordId,status:'READY',isDeleted:false});
  return {documentId:id};
}
export async function canDeleteDocument(ctx:any,d:any) {
  if(ctx.admin)return true;
  if(d.uploadedBy)return d.uploadedBy===ctx.user.id||!!ctx.member.employee_id&&d.uploadedByEmployeeId===ctx.member.employee_id;
  const rows=(await ctx.records.read(ctx.company.id,['DocumentRegistry'])).DocumentRegistry;
  return rows.some((r:any)=>r.recordId===d.documentId&&r.createdBy===ctx.user.id);
}
export async function deleteDocument(ctx:any,id:string) {
  const state=(await ctx.registry.read()).state;
  const doc=state.companies[ctx.company.id].documents?.[id];
  requireThat(doc,404,'DOCUMENT_UNAVAILABLE','Document is unavailable.');
  await authorizeDocument(ctx,doc.relatedSection,doc.relatedRecordId);
  requireThat(await canDeleteDocument(ctx,doc),403,'DOCUMENT_FORBIDDEN','Only the uploader or an admin can delete this document.');
  if(doc.status==='DELETED')return {deleted:true};
  const {error}=await ctx.db.storage.from('company-documents').remove([doc.path]);
  if(error)databaseError(error);
  await ctx.registry.transact((next:any)=>{next.companies[ctx.company.id].documents[id].status='DELETED';});
  const rows=(await ctx.records.read(ctx.company.id,['DocumentRegistry'])).DocumentRegistry;
  const row=rows.find((r:any)=>r.recordId===id);
  if(row)await ctx.records.write(ctx.company.id,'DocumentRegistry',row._row,
    {...row,isDeleted:true,status:'DELETED',recordVersion:row.recordVersion+1,updatedBy:ctx.user.id,updatedAt:Date.now()});
  return {deleted:true};
}
export function publicDocument(d:any){return {documentId:d.documentId,name:d.name,mimeType:d.mimeType,byteLength:d.byteLength};}
