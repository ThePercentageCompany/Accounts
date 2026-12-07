// deno-lint-ignore-file no-explicit-any
// Admin API for Google Drive backups and the public OAuth callback.
import { ApiError, requireThat } from './domain/errors.js';
import { backupSettingsInput, BACKUP_DEFAULTS } from './domain/backup-policy.js';
import { DriveError, oauthConfig, signState, verifyState, consentUrl, exchangeCode, sealToken, openToken, revokeToken,
  accessToken, ensureFolder } from './google-drive.ts';
import { beginDriveBackup, backupView, buildBackup } from './backup.ts';
import { tokenKey, newLinkSecret, scriptSource, backupFolderName, validScriptUrl, validLinkSecret, pingScript } from './drive-link.ts';
import { backupErrorMessage } from './domain/backup-policy.js';
import { RESTORE_BUCKET, prepareRestore, leaseApply, applyRestore, cleanupRestores, restoreState } from './backup-restore.ts';
import { restoreView, restoreConfirmed, RESTORE_UNDO_MS, RESTORE_STALE_MS } from './domain/backup-policy.js';

const ACTIVE = ['UPLOADING', 'PREPARING', 'READY'];

/** /backup/restores routes: start (Drive, upload or undo), poll, confirm and cancel. */
async function restoreRoute(ctx: any, db: any, tail: string, method: string, input: any, json: (s: number, v: any) => Response) {
  const companyId = ctx.company.id;
  const fail = (status: number, code: string, message: string): never => { throw new ApiError(status, code, message); };
  const load = async (id: string) => {
    const { data } = await db.from('backup_restores').select('*').eq('id', id).eq('company_id', companyId).maybeSingle();
    return data ?? fail(404, 'RESTORE_NOT_FOUND', 'This restore is no longer available.');
  };
  const viewOf = async (id: string) => restoreView(await load(id), Date.now());
  const cancelOthers = async (keep?: string) => {
    const { data } = await db.from('backup_restores').select('id,source,zip_path,status').eq('company_id', companyId).in('status', ACTIVE);
    for (const row of data ?? []) {
      if (row.id === keep) continue;
      await db.from('backup_restores').update({ status: 'CANCELLED', updated_at: new Date().toISOString() }).eq('id', row.id).in('status', ACTIVE);
      await db.rpc('clear_backup_restore_rows', { p_restore: row.id });
      if (row.source === 'UPLOAD' && row.zip_path) await db.storage.from(RESTORE_BUCKET).remove([row.zip_path]);
    }
  };
  const applying = async () => {
    const { data } = await db.from('backup_restores').select('id').eq('company_id', companyId).eq('status', 'APPLYING')
      .gt('updated_at', new Date(Date.now() - RESTORE_STALE_MS).toISOString());
    requireThat(!data?.length, 409, 'RESTORE_IN_PROGRESS', 'A restore is being applied to this company. Wait for it to finish.');
  };
  const id = /^\/backup\/restores\/([0-9a-f-]{36})(\/apply)?$/.exec(tail);

  if (tail === '/backup/restores/upload' && method === 'POST') {
    await applying();
    await cancelOthers();
    const { data: row, error } = await db.from('backup_restores').insert({ company_id: companyId, actor_id: ctx.user.id,
      source: 'UPLOAD', status: 'UPLOADING' }).select('*').single();
    if (error) fail(503, 'SERVICE_UNAVAILABLE', 'Could not start the upload. Retry.');
    const path = `${companyId}/upload-${row.id}.zip`;
    const signed = await db.storage.from(RESTORE_BUCKET).createSignedUploadUrl(path);
    if (signed.error) fail(503, 'SERVICE_UNAVAILABLE', 'Could not start the upload. Retry.');
    await db.from('backup_restores').update({ zip_path: path }).eq('id', row.id);
    return json(201, { restore: restoreView(row, Date.now()), upload: { bucket: RESTORE_BUCKET, path, token: signed.data.token } });
  }
  if (tail === '/backup/restores' && method === 'POST') {
    requireThat(input && ['DRIVE', 'UPLOAD', 'SAFETY'].includes(input.source), 400, 'INVALID_RESTORE', 'Choose a backup to restore.');
    await applying();
    let restoreId: string;
    if (input.source === 'UPLOAD') {
      const row = await load(String(input.restoreId ?? ''));
      requireThat(row.status === 'UPLOADING' && row.actor_id === ctx.user.id, 409, 'RESTORE_STATE_CHANGED', 'Upload the backup file again.');
      await cancelOthers(row.id);
      await db.from('backup_restores').update({ status: 'PREPARING', updated_at: new Date().toISOString() }).eq('id', row.id);
      restoreId = row.id;
    } else {
      let values: Record<string, any>;
      if (input.source === 'DRIVE') {
        const { data: run } = await db.from('drive_backup_runs').select('id,status,drive_file_id')
          .eq('id', String(input.runId ?? '')).eq('company_id', companyId).maybeSingle();
        requireThat(run?.status === 'SUCCEEDED' && run.drive_file_id, 404, 'RESTORE_FILE_MISSING', 'This backup is not available in Google Drive.');
        values = { source: 'DRIVE', source_run: run.id };
      } else {
        const earlier = await load(String(input.restoreId ?? ''));
        requireThat(earlier.status === 'APPLIED' && earlier.safety_path && Date.now() - Date.parse(earlier.applied_at) < RESTORE_UNDO_MS,
          409, 'RESTORE_UNDO_UNAVAILABLE', 'This restore can no longer be undone.');
        values = { source: 'SAFETY', source_restore: earlier.id, zip_path: earlier.safety_path };
      }
      await cancelOthers();
      const { data: row, error } = await db.from('backup_restores').insert({ company_id: companyId, actor_id: ctx.user.id,
        status: 'PREPARING', ...values }).select('id').single();
      if (error) fail(503, 'SERVICE_UNAVAILABLE', 'Could not start the restore. Retry.');
      restoreId = row.id;
    }
    const pending = later(prepareRestore(db, restoreId));
    if (pending) await pending;
    return json(202, { restore: await viewOf(restoreId) });
  }
  if (id && !id[2] && method === 'GET') return json(200, { restore: await viewOf(id[1]) });
  if (id && id[2] && method === 'POST') {
    requireThat(restoreConfirmed(input?.confirmName, ctx.company.name), 400, 'RESTORE_CONFIRMATION',
      'Type the company name exactly to confirm the restore.');
    await applying();
    const row = await leaseApply(db, id[1], companyId);
    if (!row) {
      const current = await viewOf(id[1]);
      fail(409, current.errorCode ?? 'RESTORE_STATE_CHANGED', current.errorMessage ?? 'This restore is not ready to apply.');
    }
    const pending = later(applyRestore(db, row, ctx.user.id));
    if (pending) await pending;
    return json(202, { restore: await viewOf(id[1]) });
  }
  if (id && !id[2] && method === 'DELETE') {
    const row = await load(id[1]);
    if (ACTIVE.includes(row.status)) {
      await db.from('backup_restores').update({ status: 'CANCELLED', updated_at: new Date().toISOString() }).eq('id', row.id).in('status', ACTIVE);
      await db.rpc('clear_backup_restore_rows', { p_restore: row.id });
      if (row.source === 'UPLOAD' && row.zip_path) await db.storage.from(RESTORE_BUCKET).remove([row.zip_path]);
    }
    return json(200, { restore: await viewOf(row.id) });
  }
  return fail(404, 'NOT_FOUND', 'Endpoint not found.');
}

const STATUS: Record<string, [number, string]> = {
  DRIVE_NOT_CONFIGURED: [503, 'Google Drive backups are not set up on the server yet. Ask your system administrator to finish the backup setup (docs/BACKUP_SETUP.md).'],
  DRIVE_NOT_CONNECTED: [409, 'Connect Google Drive before backing up.'],
  DRIVE_AUTH_REVOKED: [409, 'Google Drive access was removed or expired. Reconnect Google Drive.'],
  BACKUP_IN_PROGRESS: [409, 'A backup is already running for this company. Wait for it to finish.'],
  BACKUP_EXPORT_FAILED: [503, 'Company data could not be exported. Try again.'],
  DRIVE_LINK_INVALID: [400, backupErrorMessage('DRIVE_LINK_INVALID')],
  DRIVE_LINK_BROKEN: [409, 'The link answered, but not with the TPC Accounts script. Check you pasted the code shown here and deployed it as a Web app.'],
  DRIVE_LINK_ACCESS: [409, backupErrorMessage('DRIVE_LINK_ACCESS')],
  DRIVE_UNAVAILABLE: [503, 'The Drive link could not be reached. Check the link and try again.'],
};
export function driveApiError(error: unknown): never {
  if (!(error instanceof DriveError)) throw error;
  const [status, message] = STATUS[error.code] ?? [503, 'Google Drive is unavailable. Try again later.'];
  throw new ApiError(status, error.code, message);
}
const later = (promise: Promise<unknown>) => {
  const safe = promise.catch(() => { /* Recorded on the run row. */ });
  const runtime = (globalThis as any).EdgeRuntime;
  if (runtime?.waitUntil) runtime.waitUntil(safe); else return safe;
};

/** Handles /backup routes for a company admin; returns undefined for other paths. */
export async function backupRequest(ctx: any, db: any, tail: string, method: string, input: any, headers: Record<string, string>) {
  if (!tail.startsWith('/backup')) return undefined;
  requireThat(ctx.admin, 403, 'ADMIN_REQUIRED', 'Only company admins can manage backups.');
  const companyId = ctx.company.id, timeZone = ctx.company.time_zone ?? 'Asia/Dubai';
  const json = (status: number, value: any) => new Response(JSON.stringify(value), { status, headers });
  const view = async () => ({ companyName: ctx.company.name, ...(await backupView(db, companyId, timeZone)), ...(await restoreState(db, companyId)) });
  const current = async () => {
    const { data, error } = await db.from('drive_backup_settings').select('*').eq('company_id', companyId).maybeSingle();
    if (error) throw new ApiError(503, 'SERVICE_UNAVAILABLE', 'Database unavailable. Retry.');
    return data;
  };
  try {
    if (tail === '/backup' && method === 'GET') {
      await cleanupRestores(db, companyId);
      return json(200, await view());
    }
    if (tail.startsWith('/backup/restores')) return await restoreRoute(ctx, db, tail, method, input, json);
    if (tail === '/backup' && method === 'PUT') {
      const row = await current();
      const next = backupSettingsInput(input, row ? { enabled: row.enabled, dayOfMonth: row.day_of_month, hour: row.hour,
        retention: row.retention, includeDocuments: row.include_documents } : BACKUP_DEFAULTS);
      requireThat(!next.enabled || row?.refresh_token, 409, 'DRIVE_NOT_CONNECTED', 'Connect Google Drive before turning on monthly backups.');
      const { error } = await db.from('drive_backup_settings').upsert({ company_id: companyId, enabled: next.enabled,
        day_of_month: next.dayOfMonth, hour: next.hour, retention: next.retention, include_documents: next.includeDocuments,
        updated_at: new Date().toISOString() });
      if (error) throw new ApiError(503, 'SERVICE_UNAVAILABLE', 'Backup settings could not be saved. Retry.');
      return json(200, await view());
    }
    if (tail === '/backup/connect' && method === 'POST') {
      const config = oauthConfig();
      if (!config) throw new DriveError('DRIVE_NOT_CONFIGURED');
      return json(200, { url: consentUrl(config, await signState(config, { companyId, userId: ctx.user.id })) });
    }
    if (tail === '/backup/connect' && method === 'DELETE') {
      const row = await current();
      const config = oauthConfig();
      if (row?.refresh_token && config && row.provider !== 'SCRIPT') {
        try { await revokeToken(await openToken(config, row.refresh_token)); } catch { /* Token is deleted below regardless. */ }
      }
      if (row) {
        const { error } = await db.from('drive_backup_settings').update({ enabled: false, refresh_token: null, google_email: null,
          provider: 'GOOGLE', script_url: null,
          folder_id: null, connection_status: null, connected_by: null, connected_at: null, updated_at: new Date().toISOString() })
          .eq('company_id', companyId);
        if (error) throw new ApiError(503, 'SERVICE_UNAVAILABLE', 'Google Drive could not be disconnected. Retry.');
      }
      return json(200, await view());
    }
    if (tail === '/backup/link/script' && method === 'POST') {
      if (!tokenKey()) throw new DriveError('DRIVE_NOT_CONFIGURED');
      const secret = newLinkSecret();
      return json(200, { secret, folderName: backupFolderName(ctx.company.name), script: scriptSource(ctx.company.name, secret) });
    }
    if (tail === '/backup/link' && method === 'POST') {
      const key = tokenKey();
      if (!key) throw new DriveError('DRIVE_NOT_CONFIGURED');
      const url = String(input?.url ?? '').trim();
      if (!validScriptUrl(url)) throw new DriveError('DRIVE_LINK_INVALID');
      requireThat(validLinkSecret(input?.secret), 400, 'INVALID_LINK', 'Copy the script again and redeploy it.');
      const { email, folderId } = await pingScript(url, input.secret);
      const row = await current();
      const config = oauthConfig();
      if (row?.refresh_token && row.provider !== 'SCRIPT' && config) {
        try { await revokeToken(await openToken(config, row.refresh_token)); } catch { /* Replaced below. */ }
      }
      const { error } = await db.from('drive_backup_settings').upsert({ company_id: companyId, provider: 'SCRIPT', script_url: url,
        refresh_token: await sealToken(key, input.secret), google_email: email, folder_id: folderId, connection_status: 'CONNECTED',
        connected_by: ctx.user.id, connected_at: new Date().toISOString(), updated_at: new Date().toISOString(),
        // A first connection turns monthly backups on; a reconnection keeps the admin's choice.
        ...(row?.refresh_token ? {} : { enabled: true }) });
      if (error) throw new ApiError(503, 'SERVICE_UNAVAILABLE', 'The Drive link could not be saved. Retry.');
      return json(200, await view());
    }
    if (tail === '/backup/run' && method === 'POST') {
      const job = await beginDriveBackup(db, companyId, { trigger: 'MANUAL', actorId: ctx.user.id });
      const pending = later(job.finish());
      if (pending) await pending;
      return json(202, { runId: job.runId, ...(await view()) });
    }
    if (tail === '/backup/download' && method === 'GET') {
      const backup = await buildBackup(db, companyId, { includeDocuments: false, trigger: 'DOWNLOAD' });
      return new Response(backup.bytes, { headers: { ...headers, 'Content-Type': 'application/zip',
        'Content-Disposition': `attachment; filename="${backup.fileName}"`, 'Access-Control-Expose-Headers': 'Content-Disposition' } });
    }
  } catch (error) { driveApiError(error); }
  throw new ApiError(404, 'NOT_FOUND', 'Endpoint not found.');
}

/** Google redirects here after consent. The signed state names the admin and company. */
export async function driveOAuthCallback(db: any, url: URL, appOrigin: string) {
  const done = (status: string, code?: string) => new Response(null, { status: 302, headers: {
    Location: `${appOrigin}/drive-connected.html?status=${status}${code ? `&code=${encodeURIComponent(code)}` : ''}`,
    'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer' } });
  const config = oauthConfig();
  if (!config) return done('error', 'DRIVE_NOT_CONFIGURED');
  const state = await verifyState(config, url.searchParams.get('state') ?? '');
  if (!state) return done('error', 'DRIVE_STATE_INVALID');
  if (url.searchParams.get('error')) return done('cancelled');
  const code = url.searchParams.get('code') ?? '';
  if (!code || code.length > 2048) return done('error', 'DRIVE_CONNECT_FAILED');
  const [{ data: member }, { data: company }] = await Promise.all([
    db.from('company_memberships').select('role,status').eq('company_id', state.companyId).eq('user_id', state.userId).maybeSingle(),
    db.from('companies').select('id,name').eq('id', state.companyId).is('deleted_at', null).maybeSingle(),
  ]);
  if (!company || member?.role !== 'ADMIN' || member.status !== 'ACTIVE') return done('error', 'ADMIN_REQUIRED');
  try {
    const { refreshToken, email } = await exchangeCode(config, code);
    const { data: existing } = await db.from('drive_backup_settings').select('google_email,refresh_token,folder_id,provider').eq('company_id', state.companyId).maybeSingle();
    const sameAccount = existing?.provider !== 'SCRIPT' && existing?.google_email && existing.google_email === email;
    if (existing?.refresh_token && existing.provider !== 'SCRIPT' && !sameAccount) {
      try { await revokeToken(await openToken(config, existing.refresh_token)); } catch { /* Replaced below. */ }
    }
    // Create the folder now so the admin can open it straight away.
    let folderId: string | null = sameAccount ? existing.folder_id : null;
    try { folderId = await ensureFolder(await accessToken(config, refreshToken), folderId, `TPC Accounts Backups - ${company.name}`.slice(0, 200)); }
    catch { /* Created on the first backup instead. */ }
    const { error } = await db.from('drive_backup_settings').upsert({ company_id: state.companyId, refresh_token: await sealToken(config, refreshToken),
      google_email: email, folder_id: folderId, connection_status: 'CONNECTED', connected_by: state.userId, provider: 'GOOGLE', script_url: null,
      // A first connection turns monthly backups on; a reconnection keeps the admin's choice.
      ...(existing?.refresh_token ? {} : { enabled: true }),
      connected_at: new Date().toISOString(), updated_at: new Date().toISOString() });
    if (error) return done('error', 'DRIVE_CONNECT_FAILED');
    return done('connected');
  } catch (error) {
    return done('error', error instanceof DriveError ? error.code : 'DRIVE_CONNECT_FAILED');
  }
}
