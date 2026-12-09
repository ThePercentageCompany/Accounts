// deno-lint-ignore-file no-explicit-any
// "Drive link" connections: instead of Google sign-in, the admin deploys a
// small Google Apps Script web app in their own Google account and pastes its
// URL. The script runs as the admin and only touches its own backup folder;
// every request carries a per-company secret that is embedded in the script
// and stored here sealed with BACKUP_TOKEN_KEY.
import { DriveError, oauthConfig, openToken, accessToken, ensureFolder, uploadFile, pruneBackups, downloadFile } from './google-drive.ts';

/** Apps Script payloads are capped near 50 MB; base64 adds a third. */
export const LINK_MAX_BYTES = 30 * 1024 * 1024;
export const SCRIPT_VERSION = 1;
const URL_PATTERN = /^https:\/\/script\.google\.com\/(?:a\/macros\/[A-Za-z0-9.-]{1,253}|macros)\/s\/[A-Za-z0-9_-]{20,200}\/exec$/;
const SECRET_PATTERN = /^[A-Za-z0-9_-]{43}$/;

/** The sealing key alone (Drive links need no Google OAuth client). */
export function tokenKey() {
  const secret = Deno.env.get('BACKUP_TOKEN_KEY');
  return secret && secret.length >= 32 ? { secret } : null;
}

export const validScriptUrl = (url: unknown): url is string => typeof url === 'string' && URL_PATTERN.test(url.trim());
export const validLinkSecret = (secret: unknown): secret is string => typeof secret === 'string' && SECRET_PATTERN.test(secret);
export const newLinkSecret = () => btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32))))
  .replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
export const backupFolderName = (companyName: string) => `TPC Accounts Backups - ${companyName}`.slice(0, 200);

export function toBase64(data: Uint8Array) {
  let text = '';
  for (let i = 0; i < data.length; i += 0x8000) text += String.fromCharCode.apply(null, data.subarray(i, i + 0x8000) as any);
  return btoa(text);
}
export function fromBase64(value: string) {
  const text = atob(value);
  const out = new Uint8Array(text.length);
  for (let i = 0; i < text.length; i++) out[i] = text.charCodeAt(i);
  return out;
}

/** The Apps Script the admin pastes into script.google.com for one company. */
export function scriptSource(companyName: string, secret: string) {
  const folder = JSON.stringify(backupFolderName(companyName));
  return `// TPC Accounts backup link (version ${SCRIPT_VERSION}) for ${companyName.replace(/[\r\n]+/g, ' ')}.
// Saves monthly company backups into one folder of this Google Drive.
// Keep this script private: SECRET lets TPC Accounts save backups here.
const SECRET = '${secret}';
const FOLDER_NAME = ${folder};

function doPost(e) {
  let result;
  try {
    const request = JSON.parse(e.postData.contents);
    result = request.secret === SECRET ? handle_(request) : { ok: false, error: 'UNAUTHORIZED' };
  } catch (error) {
    result = { ok: false, error: String((error && error.message) || error).slice(0, 300) };
  }
  return ContentService.createTextOutput(JSON.stringify(result)).setMimeType(ContentService.MimeType.JSON);
}

function doGet() {
  return ContentService.createTextOutput('TPC Accounts backup link is working. Paste this page address into TPC Accounts.');
}

function folder_() {
  const properties = PropertiesService.getScriptProperties();
  const id = properties.getProperty('folderId');
  if (id) {
    try { const existing = DriveApp.getFolderById(id); if (!existing.isTrashed()) return existing; } catch (error) {}
  }
  const created = DriveApp.createFolder(FOLDER_NAME);
  properties.setProperty('folderId', created.getId());
  return created;
}

function backups_(folder) {
  const files = [];
  const iterator = folder.getFiles();
  while (iterator.hasNext()) {
    const file = iterator.next();
    if (file.getName().indexOf('TPC-Backup_') === 0) files.push(file);
  }
  return files.sort(function (a, b) { return b.getDateCreated() - a.getDateCreated(); });
}

function inFolder_(file, folder) {
  const parents = file.getParents();
  while (parents.hasNext()) if (parents.next().getId() === folder.getId()) return true;
  return false;
}

function handle_(request) {
  const folder = folder_();
  if (request.action === 'ping') {
    return { ok: true, version: ${SCRIPT_VERSION}, email: Session.getEffectiveUser().getEmail(), folderId: folder.getId() };
  }
  if (request.action === 'upload') {
    const blob = Utilities.newBlob(Utilities.base64Decode(request.data), 'application/zip', request.name);
    const file = folder.createFile(blob);
    file.setDescription('TPC Accounts company backup');
    let trashed = 0;
    if (request.keep > 0) backups_(folder).slice(request.keep).forEach(function (old) { old.setTrashed(true); trashed++; });
    return { ok: true, id: file.getId(), folderId: folder.getId(), size: file.getSize(), trashed: trashed };
  }
  if (request.action === 'download') {
    let file;
    try { file = DriveApp.getFileById(request.id); } catch (error) { return { ok: false, error: 'NOT_FOUND' }; }
    if (file.isTrashed() || !inFolder_(file, folder)) return { ok: false, error: 'NOT_FOUND' };
    return { ok: true, data: Utilities.base64Encode(file.getBlob().getBytes()) };
  }
  return { ok: false, error: 'UNKNOWN_ACTION' };
}
`;
}

/**
 * Calls the admin's script. Apps Script answers a POST with a redirect to
 * script.googleusercontent.com, which is fetched with GET; a redirect to the
 * Google sign-in page means the deployment is not shared with "Anyone".
 */
export async function callScript(url: string, secret: string, body: Record<string, unknown>, timeoutMs = 280000) {
  if (!validScriptUrl(url)) throw new DriveError('DRIVE_LINK_INVALID');
  const signal = AbortSignal.timeout(timeoutMs);
  let response: Response;
  try {
    response = await fetch(url, { method: 'POST', redirect: 'manual', signal,
      headers: { 'Content-Type': 'text/plain;charset=utf-8' }, body: JSON.stringify({ ...body, secret }) });
    for (let hops = 0; response.status >= 300 && response.status < 400 && hops < 3; hops++) {
      const next = new URL(response.headers.get('Location') ?? '', url);
      await response.body?.cancel();
      if (next.hostname === 'accounts.google.com') throw new DriveError('DRIVE_LINK_ACCESS');
      if (next.protocol !== 'https:' || !/(^|\.)(googleusercontent\.com|script\.google\.com)$/.test(next.hostname)) {
        throw new DriveError('DRIVE_LINK_BROKEN');
      }
      response = await fetch(next, { redirect: 'manual', signal });
    }
  } catch (error) {
    if (error instanceof DriveError) throw error;
    throw new DriveError('DRIVE_UNAVAILABLE');
  }
  if (response.status === 404 || response.status === 403) throw new DriveError('DRIVE_LINK_BROKEN');
  if (response.status === 429 || response.status >= 500) throw new DriveError('DRIVE_UNAVAILABLE');
  const result = await response.json().catch(() => null);
  if (!result || typeof result !== 'object') throw new DriveError('DRIVE_LINK_BROKEN');
  if (result.ok === true) return result as any;
  const error = String(result.error ?? '');
  if (error === 'UNAUTHORIZED') throw new DriveError('DRIVE_LINK_BROKEN');
  if (error === 'NOT_FOUND') throw new DriveError('RESTORE_FILE_MISSING');
  if (/quota|storage|limit exceeded/i.test(error)) throw new DriveError('DRIVE_QUOTA_EXCEEDED');
  if (/authoriz|permission|access denied/i.test(error)) throw new DriveError('DRIVE_LINK_BROKEN');
  console.error('Drive link script reported an error', JSON.stringify({ error: error.slice(0, 300) }));
  throw new DriveError('DRIVE_UPLOAD_FAILED');
}

/** Checks a pasted link; returns the Google account and folder it saves into. */
export async function pingScript(url: string, secret: string) {
  const result = await callScript(url, secret, { action: 'ping' }, 60000);
  return { email: String(result.email ?? '').slice(0, 320), folderId: typeof result.folderId === 'string' ? result.folderId : null };
}

type Target = {
  upload(name: string, data: Uint8Array<ArrayBuffer>, companyId: string): Promise<{ fileId: string; folderId: string | null }>;
  download(fileId: string): Promise<Uint8Array>;
};

/**
 * The connected Drive of a company, whichever way it was connected.
 * `settings` is its drive_backup_settings row.
 */
export async function openDrive(settings: any, companyName: string): Promise<Target> {
  if (!settings?.refresh_token || settings.connection_status !== 'CONNECTED') {
    throw new DriveError(settings?.connection_status === 'RECONNECT_REQUIRED' ? 'DRIVE_AUTH_REVOKED' : 'DRIVE_NOT_CONNECTED');
  }
  if (settings.provider === 'SCRIPT') {
    const key = tokenKey();
    if (!key) throw new DriveError('DRIVE_NOT_CONFIGURED');
    const secret = await openToken(key, settings.refresh_token);
    return {
      async upload(name, data) {
        if (data.length > LINK_MAX_BYTES) throw new DriveError('DRIVE_LINK_TOO_LARGE');
        const result = await callScript(settings.script_url, secret, { action: 'upload', name, keep: settings.retention, data: toBase64(data) });
        if (typeof result.id !== 'string') throw new DriveError('DRIVE_UPLOAD_FAILED');
        return { fileId: result.id, folderId: typeof result.folderId === 'string' ? result.folderId : settings.folder_id };
      },
      async download(fileId) {
        if (!/^[A-Za-z0-9_-]{10,200}$/.test(fileId)) throw new DriveError('RESTORE_FILE_MISSING');
        const result = await callScript(settings.script_url, secret, { action: 'download', id: fileId });
        try { return fromBase64(String(result.data)); } catch { throw new DriveError('RESTORE_FILE_MISSING'); }
      },
    };
  }
  const config = oauthConfig();
  if (!config) throw new DriveError('DRIVE_NOT_CONFIGURED');
  const token = await accessToken(config, await openToken(config, settings.refresh_token));
  return {
    async upload(name, data, companyId) {
      const folderId = await ensureFolder(token, settings.folder_id, backupFolderName(companyName));
      const fileId = await uploadFile(token, folderId, name, data, companyId);
      try { await pruneBackups(token, folderId, companyId, settings.retention); } catch { /* Retention retries next month. */ }
      return { fileId, folderId };
    },
    download: (fileId) => downloadFile(token, fileId),
  };
}
