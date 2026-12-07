// deno-lint-ignore-file no-explicit-any
// Company backups: a complete ZIP export of one company, uploaded to the
// admin's Google Drive monthly (worker) or on demand (admin API).
import { zipSync, strToU8 } from 'npm:fflate@0.8.2';
import { DriveError, oauthConfig } from './google-drive.ts';
import { openDrive, tokenKey } from './drive-link.ts';
import { BACKUP_DEFAULTS, MAX_DOCUMENT_BYTES, STALE_RUN_MS, backupFileName, backupPeriod, nextBackup, runView } from './domain/backup-policy.js';

export const BACKUP_FORMAT = { name: 'tpc-company-backup', version: 1 };

export const hex = async (data: Uint8Array<ArrayBuffer>) =>
  [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(b => b.toString(16).padStart(2, '0')).join('');
const safeName = (name: string) => String(name ?? 'file').replace(/[^A-Za-z0-9._-]+/g, '_').slice(0, 100) || 'file';
/** ZIP entry of an uploaded document; restore reads files back by the same name. */
export const documentEntry = (d: { documentId: string; name: string }) => `documents/${d.documentId}_${safeName(d.name)}`;

async function check<T>(promise: PromiseLike<{ data: T; error: any }>): Promise<T> {
  const { data, error } = await promise;
  if (error) throw new DriveError('BACKUP_EXPORT_FAILED');
  return data;
}

/** Builds the ZIP: manifest, company metadata, every record section and optionally uploaded documents. */
export async function buildBackup(db: any, companyId: string, options: { includeDocuments: boolean; trigger: string; now?: Date }) {
  const now = options.now ?? new Date();
  const company = await check<any>(db.from('companies').select('*').eq('id', companyId).is('deleted_at', null).single());
  const [memberships, permissions] = await Promise.all([
    check<any[]>(db.from('company_memberships').select('employee_id,role,status,created_at,user_id').eq('company_id', companyId)),
    check<any[]>(db.from('section_permissions').select('user_id,section,scope,can_write').eq('company_id', companyId)),
  ]);
  const sections: Record<string, any[]> = {};
  for (let section = '', ordinal = 0; ;) {
    const page = await check<any[]>(db.rpc('drive_backup_records_page', { p_company: companyId, p_section: section, p_ordinal: ordinal, p_limit: 1000 }));
    for (const r of page) (sections[r.section] ??= []).push({ recordId: r.record_id, ordinal: Number(r.ordinal),
      version: Number(r.version), deleted: r.deleted, updatedAt: r.updated_at, payload: r.payload });
    if (page.length < 1000) break;
    section = page[page.length - 1].section; ordinal = Number(page[page.length - 1].ordinal);
  }
  const taskTables: Record<string, any[]> = {};
  for (const table of ['tasks', 'task_comments', 'task_activity']) {
    const rows: any[] = taskTables[table] = [];
    for (let ordinal = 0; ;) {
      const page = await check<any[]>(db.rpc('drive_backup_task_page', { p_company: companyId, p_table: table, p_ordinal: ordinal, p_limit: 1000 }));
      rows.push(...page.map(r => ({ recordId: r.record_id, ordinal: Number(r.ordinal), deleted: r.deleted, payload: r.payload })));
      if (page.length < 1000) break;
      ordinal = Number(page[page.length - 1].ordinal);
    }
  }

  const files: Record<string, Uint8Array<ArrayBuffer>> = {};
  const json = (value: any) => strToU8(JSON.stringify(value, null, 1)) as Uint8Array<ArrayBuffer>;
  files['company.json'] = json({ company, memberships, sectionPermissions: permissions });
  for (const [section, rows] of Object.entries(sections)) files[`records/${safeName(section)}.json`] = json(rows);
  for (const [table, rows] of Object.entries(taskTables)) files[`tasks/${table}.json`] = json(rows);

  const documents = { included: 0, skipped: [] as { documentId: string; name: string; reason: string }[] };
  if (options.includeDocuments) {
    let total = 0;
    const descriptors = Object.values(company.configuration?.documents ?? {}).filter((d: any) => d?.path && d.status !== 'DELETED') as any[];
    for (const d of descriptors) {
      if (total >= MAX_DOCUMENT_BYTES) { documents.skipped.push({ documentId: d.documentId, name: d.name, reason: 'SIZE_LIMIT' }); continue; }
      const { data, error } = await db.storage.from('company-documents').download(d.path);
      if (error || !data) { documents.skipped.push({ documentId: d.documentId, name: d.name, reason: 'UNAVAILABLE' }); continue; }
      const content = new Uint8Array(await data.arrayBuffer());
      if (total + content.length > MAX_DOCUMENT_BYTES) { documents.skipped.push({ documentId: d.documentId, name: d.name, reason: 'SIZE_LIMIT' }); continue; }
      total += content.length;
      files[documentEntry(d)] = content;
      documents.included++;
    }
  }

  const checksums: Record<string, string> = {};
  for (const [path, content] of Object.entries(files)) checksums[path] = await hex(content);
  const counts = Object.fromEntries([...Object.entries(sections), ...Object.entries(taskTables).map(([t, r]) => [`tasks/${t}`, r])]
    .map(([name, rows]) => [name, (rows as any[]).length]));
  const recordCount = Object.values(counts).reduce((a: number, b) => a + (b as number), 0);
  files['manifest.json'] = json({ format: BACKUP_FORMAT.name, formatVersion: BACKUP_FORMAT.version,
    companyId, companyName: company.name, timeZone: company.time_zone, createdAt: now.toISOString(),
    period: backupPeriod(now, company.time_zone), trigger: options.trigger, recordCount, counts, documents, checksums,
    readme: 'Each records/<Section>.json holds every record version-stamped with its payload, including deleted records. ' +
      'tasks/*.json hold task data. company.json holds the company settings, memberships and permissions.' });
  const zip = zipSync(files, { level: 6, mtime: now }) as Uint8Array<ArrayBuffer>;
  return { bytes: zip, fileName: backupFileName(company.name, now, company.time_zone), recordCount, company };
}

async function settingsRow(db: any, companyId: string) {
  return await check<any>(db.from('drive_backup_settings').select('*').eq('company_id', companyId).maybeSingle());
}

/**
 * Starts one backup to Drive: takes the company lease and records a RUNNING
 * run, then returns `finish`, which exports, uploads and releases the lease.
 * Scheduled runs arrive already leased by claim_due_drive_backups.
 */
export async function beginDriveBackup(db: any, companyId: string, run: { trigger: 'SCHEDULED' | 'MANUAL'; actorId?: string; period?: string; leased?: boolean }) {
  if (!run.leased) {
    const now = new Date().toISOString();
    const leased = await check<any[]>(db.from('drive_backup_settings').update({ lock_until: new Date(Date.now() + 15 * 60 * 1000).toISOString() })
      .eq('company_id', companyId).not('refresh_token', 'is', null).or(`lock_until.is.null,lock_until.lt."${now}"`).select('company_id'));
    if (!leased.length) throw new DriveError((await settingsRow(db, companyId))?.refresh_token ? 'BACKUP_IN_PROGRESS' : 'DRIVE_NOT_CONNECTED');
  }
  const settings = await settingsRow(db, companyId);
  const release = async (values: Record<string, any> = {}) => {
    await db.from('drive_backup_settings').update({ ...values, lock_until: null, updated_at: new Date().toISOString() }).eq('company_id', companyId);
  };
  if (!settings?.refresh_token || settings.connection_status !== 'CONNECTED') {
    await release();
    throw new DriveError(settings?.connection_status === 'RECONNECT_REQUIRED' ? 'DRIVE_AUTH_REVOKED' : 'DRIVE_NOT_CONNECTED');
  }
  await db.from('drive_backup_runs').update({ status: 'FAILED', error_code: 'BACKUP_TIMED_OUT', finished_at: new Date().toISOString() })
    .eq('company_id', companyId).eq('status', 'RUNNING').lt('started_at', new Date(Date.now() - STALE_RUN_MS).toISOString());
  let record: any;
  try {
    record = await check<any>(db.from('drive_backup_runs').insert({ company_id: companyId, trigger: run.trigger, status: 'RUNNING',
      period: run.period ?? null, actor_id: run.actorId ?? null }).select('id').single());
  } catch (error) { await release(); throw error; }
  return { runId: record.id as string, finish: () => finishDriveBackup(db, companyId, run, settings, record.id, release) };
}

async function finishDriveBackup(db: any, companyId: string,
  run: { trigger: 'SCHEDULED' | 'MANUAL'; period?: string }, settings: any, runId: string, release: (values?: Record<string, any>) => Promise<void>) {
  const record = { id: runId };
  try {
    let backup;
    try { backup = await buildBackup(db, companyId, { includeDocuments: settings.include_documents, trigger: run.trigger }); }
    catch (e) { throw e instanceof DriveError ? e : new DriveError('BACKUP_EXPORT_FAILED'); }
    const drive = await openDrive(settings, backup.company.name);
    const { fileId, folderId } = await drive.upload(backup.fileName, backup.bytes, companyId);
    await db.from('drive_backup_runs').update({ status: 'SUCCEEDED', finished_at: new Date().toISOString(), file_name: backup.fileName,
      drive_file_id: fileId, size_bytes: backup.bytes.length, record_count: backup.recordCount }).eq('id', record.id);
    await release({ folder_id: folderId, ...(run.trigger === 'SCHEDULED' && run.period
      ? { last_success_period: run.period, failed_period: null, failed_attempts: 0 } : {}) });
    return record.id as string;
  } catch (error) {
    const code = error instanceof DriveError ? error.code : 'BACKUP_EXPORT_FAILED';
    await db.from('drive_backup_runs').update({ status: 'FAILED', finished_at: new Date().toISOString(), error_code: code }).eq('id', record.id);
    const failures = run.trigger === 'SCHEDULED' && run.period
      ? { failed_period: run.period, failed_attempts: settings.failed_period === run.period ? settings.failed_attempts + 1 : 1 } : {};
    await release({ ...failures, ...(['DRIVE_AUTH_REVOKED', 'DRIVE_LINK_BROKEN', 'DRIVE_LINK_ACCESS'].includes(code) ? { connection_status: 'RECONNECT_REQUIRED' } : {}) });
    throw new DriveError(code);
  }
}

/** The admin Settings view of a company's backup configuration and history. */
export async function backupView(db: any, companyId: string, timeZone: string) {
  const [row, runs] = await Promise.all([
    settingsRow(db, companyId),
    check<any[]>(db.from('drive_backup_runs').select('*').eq('company_id', companyId).order('started_at', { ascending: false }).limit(12)),
  ]);
  const settings = row ? { enabled: row.enabled, dayOfMonth: row.day_of_month, hour: row.hour, retention: row.retention,
    includeDocuments: row.include_documents } : { ...BACKUP_DEFAULTS };
  const connected = !!row?.refresh_token;
  const now = new Date();
  return {
    oauthConfigured: !!oauthConfig(),
    linkConfigured: !!tokenKey(),
    timeZone,
    settings,
    connection: { connected, provider: connected ? row.provider ?? 'GOOGLE' : null, email: connected ? row.google_email ?? '' : null, status: connected ? row.connection_status : null,
      connectedAt: connected ? row.connected_at : null,
      folderUrl: connected && row.folder_id ? `https://drive.google.com/drive/folders/${encodeURIComponent(row.folder_id)}` : null },
    lastSuccessPeriod: row?.last_success_period ?? null,
    ...nextBackup(settings, { connected, connectionStatus: row?.connection_status, lastSuccessPeriod: row?.last_success_period ?? null }, now, timeZone),
    runs: runs.map(r => runView(r, now.getTime())),
  };
}
