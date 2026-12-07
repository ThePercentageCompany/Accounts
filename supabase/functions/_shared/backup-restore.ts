// deno-lint-ignore-file no-explicit-any
// Restoring a company from one of its backups: fetch → validate → stage →
// preview (admin reviews) → safety backup → atomic apply in Postgres.
import { unzipSync, strFromU8 } from 'npm:fflate@0.8.2';
import { DriveError } from './google-drive.ts';
import { openDrive } from './drive-link.ts';
import { BACKUP_FORMAT, buildBackup, documentEntry, hex } from './backup.ts';
import { RESTORE_CONFIRM_MS, RESTORE_UNDO_MS, restoreView } from './domain/backup-policy.js';

export const RESTORE_BUCKET = 'company-backups';
const MAX_ZIP_BYTES = 300 * 1024 * 1024;
const MAX_UNZIPPED_BYTES = 800 * 1024 * 1024;

export class RestoreError extends DriveError {}

/** Parses and verifies a backup ZIP for one company. Throws RestoreError codes. */
export async function parseBackup(bytes: Uint8Array, companyId: string) {
  if (bytes.length > MAX_ZIP_BYTES) throw new RestoreError('RESTORE_TOO_LARGE');
  let files: Record<string, Uint8Array>;
  let total = 0;
  try {
    files = unzipSync(bytes, { filter: (f) => {
      total += f.originalSize;
      if (total > MAX_UNZIPPED_BYTES) throw new RestoreError('RESTORE_TOO_LARGE');
      return true;
    } });
  } catch (e) {
    if (e instanceof RestoreError) throw e;
    throw new RestoreError('RESTORE_INVALID_FILE');
  }
  const read = (path: string) => {
    try { return JSON.parse(strFromU8(files[path])); } catch { throw new RestoreError('RESTORE_INVALID_FILE'); }
  };
  if (!files['manifest.json']) throw new RestoreError('RESTORE_INVALID_FILE');
  const manifest = read('manifest.json');
  if (manifest?.format !== BACKUP_FORMAT.name || typeof manifest.checksums !== 'object' || !manifest.checksums)
    throw new RestoreError('RESTORE_INVALID_FILE');
  if (manifest.formatVersion !== BACKUP_FORMAT.version) throw new RestoreError('RESTORE_UNSUPPORTED_VERSION');
  if (manifest.companyId !== companyId) throw new RestoreError('RESTORE_WRONG_COMPANY');

  // Every file must be listed with a matching SHA-256, and every listed file present.
  const paths = Object.keys(files).filter(p => p !== 'manifest.json' && !p.endsWith('/'));
  if (paths.length !== Object.keys(manifest.checksums).length) throw new RestoreError('RESTORE_CORRUPT');
  for (const path of paths) {
    const expected = manifest.checksums[path];
    if (typeof expected !== 'string' || expected !== await hex(files[path] as Uint8Array<ArrayBuffer>)) throw new RestoreError('RESTORE_CORRUPT');
  }
  if (!files['company.json']) throw new RestoreError('RESTORE_INVALID_FILE');
  const company = read('company.json').company;
  const configuration = company?.configuration;
  if (company?.id !== companyId || !configuration || typeof configuration !== 'object' || Array.isArray(configuration))
    throw new RestoreError('RESTORE_INVALID_FILE');

  const rows: { section: string; recordId: string; ordinal: number; payload: any }[] = [];
  for (const path of paths.filter(p => /^records\/[A-Za-z]{1,64}\.json$/.test(p))) {
    const section = path.slice('records/'.length, -'.json'.length);
    const records = read(path);
    if (!Array.isArray(records)) throw new RestoreError('RESTORE_INVALID_FILE');
    for (const r of records) {
      if (!r || typeof r.recordId !== 'string' || !Number.isSafeInteger(r.ordinal) || r.ordinal < 1 ||
          !r.payload || typeof r.payload !== 'object' || Array.isArray(r.payload)) throw new RestoreError('RESTORE_INVALID_FILE');
      rows.push({ section, recordId: r.recordId, ordinal: r.ordinal, payload: r.payload });
    }
  }
  if (!rows.some(r => r.section === 'CompanyProfile')) throw new RestoreError('RESTORE_INVALID_FILE');
  return { manifest, configuration, rows, files };
}

async function storageBytes(db: any, path: string) {
  const { data, error } = await db.storage.from(RESTORE_BUCKET).download(path);
  if (error || !data) throw new RestoreError('RESTORE_FILE_MISSING');
  return new Uint8Array(await data.arrayBuffer());
}

/** The backup ZIP a restore reads from: a Drive backup, an uploaded file or a safety copy. */
async function sourceBytes(db: any, restore: any) {
  if (restore.source !== 'DRIVE') return storageBytes(db, restore.zip_path);
  const [{ data: run }, { data: settings }] = await Promise.all([
    db.from('drive_backup_runs').select('drive_file_id').eq('id', restore.source_run).eq('company_id', restore.company_id).maybeSingle(),
    db.from('drive_backup_settings').select('*').eq('company_id', restore.company_id).maybeSingle(),
  ]);
  if (!run?.drive_file_id) throw new RestoreError('RESTORE_FILE_MISSING');
  if (!settings?.refresh_token || settings.connection_status !== 'CONNECTED') throw new DriveError('DRIVE_AUTH_REVOKED');
  return (await openDrive(settings, '')).download(run.drive_file_id);
}

const codeOf = (error: unknown, fallback: string) => {
  if (error instanceof DriveError) return error.code;
  const message = String((error as any)?.message ?? '');
  return ['RESTORE_STATE_CHANGED', 'RESTORE_INVALID_FILE', 'ADMIN_REQUIRED', 'WORKSPACE_CHANGED'].find(c => message.includes(c)) ?? fallback;
};
async function fail(db: any, restoreId: string, code: string) {
  await db.from('backup_restores').update({ status: 'FAILED', error_code: code, updated_at: new Date().toISOString() })
    .eq('id', restoreId).in('status', ['UPLOADING', 'PREPARING', 'READY', 'APPLYING']);
  await db.rpc('clear_backup_restore_rows', { p_restore: restoreId });
}

/** Background step 1: read and verify the backup, stage its records and compute the preview. */
export async function prepareRestore(db: any, restoreId: string) {
  const { data: restore } = await db.from('backup_restores').select('*').eq('id', restoreId).maybeSingle();
  if (!restore || restore.status !== 'PREPARING') return;
  try {
    const parsed = await parseBackup(await sourceBytes(db, restore), restore.company_id);
    const cleared = await db.rpc('clear_backup_restore_rows', { p_restore: restoreId });
    if (cleared.error) throw new RestoreError('RESTORE_INCOMPATIBLE');
    for (let start = 0; start < parsed.rows.length; start += 500) {
      const { error } = await db.rpc('stage_backup_restore_rows', { p_restore: restoreId, p_rows: parsed.rows.slice(start, start + 500) });
      if (error) throw new RestoreError(codeOf(error, 'RESTORE_INVALID_FILE'));
      await db.from('backup_restores').update({ updated_at: new Date().toISOString() }).eq('id', restoreId);
    }
    const { data: preview, error } = await db.rpc('backup_restore_preview', { p_restore: restoreId });
    if (error) throw new RestoreError('RESTORE_INCOMPATIBLE');
    const m = parsed.manifest;
    const updated = await db.from('backup_restores').update({ status: 'READY', backup_created_at: m.createdAt,
      configuration: parsed.configuration, updated_at: new Date().toISOString(),
      preview: { ...preview, backup: { createdAt: m.createdAt, trigger: m.trigger, companyName: m.companyName,
        recordCount: m.recordCount, documents: m.documents?.included ?? 0 } } })
      .eq('id', restoreId).eq('status', 'PREPARING').select('id');
    if (!updated.data?.length) await db.rpc('clear_backup_restore_rows', { p_restore: restoreId });
  } catch (error) {
    await fail(db, restoreId, codeOf(error, 'RESTORE_INVALID_FILE'));
  }
}

/** Moves a reviewed restore to APPLYING; only one confirmation can win. */
export async function leaseApply(db: any, restoreId: string, companyId: string) {
  const { data } = await db.from('backup_restores').update({ status: 'APPLYING', updated_at: new Date().toISOString() })
    .eq('id', restoreId).eq('company_id', companyId).eq('status', 'READY')
    .gt('created_at', new Date(Date.now() - RESTORE_CONFIRM_MS).toISOString()).select('*');
  return data?.[0] ?? null;
}

/**
 * Background step 2: save a safety backup of the current data, bring back
 * missing document files, then apply the staged records atomically.
 */
export async function applyRestore(db: any, restore: any, actorId: string) {
  const companyId = restore.company_id;
  const safetyPath = `${companyId}/safety-${restore.id}.zip`;
  let safetySaved = false;
  try {
    const safety = await buildBackup(db, companyId, { includeDocuments: false, trigger: 'PRE_RESTORE' });
    const saved = await db.storage.from(RESTORE_BUCKET).upload(safetyPath, safety.bytes, { contentType: 'application/zip', upsert: true });
    if (saved.error) throw new RestoreError('BACKUP_EXPORT_FAILED');
    safetySaved = true;
    await db.from('backup_restores').update({ safety_path: safetyPath, updated_at: new Date().toISOString() }).eq('id', restore.id);

    const { data: company } = await db.from('companies').select('configuration').eq('id', companyId).single();
    const configuration = { ...restore.configuration, documents: await mergeDocuments(db, restore, company?.configuration?.documents ?? {}) };
    const { error } = await db.rpc('apply_backup_restore', { p_restore: restore.id, p_actor: actorId, p_configuration: configuration });
    if (error) throw new RestoreError(codeOf(error, 'RESTORE_INCOMPATIBLE'));
    if (restore.source === 'UPLOAD' && restore.zip_path) await db.storage.from(RESTORE_BUCKET).remove([restore.zip_path]);
  } catch (error) {
    await fail(db, restore.id, codeOf(error, 'RESTORE_INCOMPATIBLE'));
    // Nothing changed, so the safety copy is not needed.
    if (safetySaved) {
      await db.storage.from(RESTORE_BUCKET).remove([safetyPath]);
      await db.from('backup_restores').update({ safety_path: null }).eq('id', restore.id);
    }
  }
}

/**
 * Current documents stay. Documents active in the backup but deleted or
 * missing now come back only when the backup contains their file.
 */
async function mergeDocuments(db: any, restore: any, current: Record<string, any>) {
  const merged: Record<string, any> = { ...current };
  const wanted = Object.entries(restore.configuration?.documents ?? {}).filter(([key, d]: [string, any]) =>
    d?.path && d.status !== 'DELETED' && (!current[key] || current[key].status === 'DELETED'));
  if (!wanted.length || !restore.preview?.backup?.documents) return merged;
  const { files } = await parseBackup(await sourceBytes(db, restore), restore.company_id);
  for (const [key, d] of wanted as [string, any][]) {
    const content = files[documentEntry(d)];
    if (!content || !String(d.path).startsWith(`${restore.company_id}/`)) continue;
    const { error } = await db.storage.from('company-documents').upload(d.path, content, { contentType: d.mimeType, upsert: true });
    if (!error) merged[key] = d;
  }
  return merged;
}

/** Expires abandoned restores and safety copies older than the undo window. */
export async function cleanupRestores(db: any, companyId: string) {
  const now = Date.now();
  const { data: rows } = await db.from('backup_restores').select('*').eq('company_id', companyId)
    .or('status.in.(UPLOADING,PREPARING,READY,APPLYING),safety_path.not.is.null');
  for (const row of rows ?? []) {
    const view = restoreView(row, now);
    if (['UPLOADING', 'PREPARING', 'READY', 'APPLYING'].includes(row.status) && view.status === 'FAILED') {
      await fail(db, row.id, view.errorCode!);
      if (row.source === 'UPLOAD' && row.zip_path) await db.storage.from(RESTORE_BUCKET).remove([row.zip_path]);
    }
    if (row.safety_path && row.status !== 'APPLYING' && (row.status !== 'APPLIED' || now - Date.parse(row.applied_at) > RESTORE_UNDO_MS)) {
      // Keep a safety copy another restore still reads from.
      const { data: users } = await db.from('backup_restores').select('id').eq('zip_path', row.safety_path)
        .in('status', ['PREPARING', 'READY', 'APPLYING']);
      if (users?.length) continue;
      await db.storage.from(RESTORE_BUCKET).remove([row.safety_path]);
      await db.from('backup_restores').update({ safety_path: null }).eq('id', row.id);
    }
  }
}

/** Restore state for the Backups view: one in progress and the latest undoable restore. */
export async function restoreState(db: any, companyId: string) {
  const now = Date.now();
  const { data: rows } = await db.from('backup_restores').select('*').eq('company_id', companyId)
    .order('created_at', { ascending: false }).limit(10);
  const active = (rows ?? []).map((r: any) => restoreView(r, now))
    .find((r: any) => ['PREPARING', 'READY', 'APPLYING'].includes(r.status));
  const undo = (rows ?? []).find((r: any) => r.status === 'APPLIED' && r.safety_path && now - Date.parse(r.applied_at) < RESTORE_UNDO_MS);
  return { activeRestore: active ?? null,
    lastRestore: undo ? { id: undo.id, appliedAt: undo.applied_at, backupCreatedAt: undo.backup_created_at, source: undo.source,
      undoUntil: new Date(Date.parse(undo.applied_at) + RESTORE_UNDO_MS).toISOString() } : null };
}

