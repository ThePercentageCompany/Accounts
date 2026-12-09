// deno-lint-ignore-file no-explicit-any
// Google OAuth (drive.file scope) and the few Drive v3 calls backups need.
// drive.file only grants access to files this app creates, so a leaked token
// cannot read the rest of the admin's Drive.
import { backupsToPrune } from './domain/backup-policy.js';

export class DriveError extends Error {
  constructor(public code: string) { super(code); }
}
const SCOPE = 'https://www.googleapis.com/auth/drive.file';
const FOLDER = 'application/vnd.google-apps.folder';
const bytes = (value: string) => new TextEncoder().encode(value);
const b64 = (value: Uint8Array) => btoa(String.fromCharCode(...value)).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
const unb64 = (value: string) => Uint8Array.from(atob(value.replaceAll('-', '+').replaceAll('_', '/')), c => c.charCodeAt(0));

export function oauthConfig() {
  const clientId = Deno.env.get('GOOGLE_OAUTH_CLIENT_ID'), clientSecret = Deno.env.get('GOOGLE_OAUTH_CLIENT_SECRET');
  const secret = Deno.env.get('BACKUP_TOKEN_KEY');
  if (!clientId || !clientSecret || !secret || secret.length < 32) return null;
  const redirectUri = Deno.env.get('GOOGLE_OAUTH_REDIRECT_URI') ??
    `${Deno.env.get('SUPABASE_URL')}/functions/v1/api/v1/backup/google/callback`;
  return { clientId, clientSecret, redirectUri, secret };
}
type Config = NonNullable<ReturnType<typeof oauthConfig>>;

// Separate keys for encryption and state signing are derived from one secret.
async function key(secret: string, purpose: 'encrypt' | 'state') {
  const material = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes(`tpc-drive-backup:${purpose}:${secret}`)));
  return purpose === 'encrypt'
    ? crypto.subtle.importKey('raw', material, 'AES-GCM', false, ['encrypt', 'decrypt'])
    : crypto.subtle.importKey('raw', material, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']);
}
export async function sealToken(config: { secret: string }, token: string) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await key(config.secret, 'encrypt'), bytes(token)));
  return `v1.${b64(iv)}.${b64(sealed)}`;
}
export async function openToken(config: { secret: string }, sealed: string) {
  const [version, iv, data] = sealed.split('.');
  if (version !== 'v1' || !iv || !data) throw new DriveError('DRIVE_AUTH_REVOKED');
  try {
    return new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(iv) }, await key(config.secret, 'encrypt'), unb64(data)));
  } catch { throw new DriveError('DRIVE_AUTH_REVOKED'); }
}

/** Signed, expiring OAuth state binding the consent to one admin and company. */
export async function signState(config: Config, value: { companyId: string; userId: string }) {
  const payload = b64(bytes(JSON.stringify({ ...value, exp: Date.now() + 10 * 60 * 1000, nonce: b64(crypto.getRandomValues(new Uint8Array(12))) })));
  const signature = new Uint8Array(await crypto.subtle.sign('HMAC', await key(config.secret, 'state'), bytes(payload)));
  return `${payload}.${b64(signature)}`;
}
export async function verifyState(config: Config, state: string): Promise<{ companyId: string; userId: string } | null> {
  const [payload, signature] = (state ?? '').split('.');
  if (!payload || !signature || state.length > 1024) return null;
  try {
    if (!await crypto.subtle.verify('HMAC', await key(config.secret, 'state'), unb64(signature), bytes(payload))) return null;
    const value = JSON.parse(new TextDecoder().decode(unb64(payload)));
    if (typeof value.exp !== 'number' || value.exp < Date.now()) return null;
    if (!/^[A-Za-z0-9_-]{43}$/.test(value.companyId) || !/^[0-9a-f-]{36}$/i.test(value.userId)) return null;
    return { companyId: value.companyId, userId: value.userId };
  } catch { return null; }
}

export function consentUrl(config: Config, state: string) {
  const url = new URL('https://accounts.google.com/o/oauth2/v2/auth');
  url.search = new URLSearchParams({ client_id: config.clientId, redirect_uri: config.redirectUri, response_type: 'code',
    scope: `openid email ${SCOPE}`, access_type: 'offline', prompt: 'consent', include_granted_scopes: 'true', state }).toString();
  return url.toString();
}

async function google(url: string, init: RequestInit = {}) {
  try { return await fetch(url, { ...init, signal: AbortSignal.timeout(60000) }); }
  catch { throw new DriveError('DRIVE_UNAVAILABLE'); }
}

export async function exchangeCode(config: Config, code: string) {
  const response = await google('https://oauth2.googleapis.com/token', { method: 'POST', body: new URLSearchParams({
    code, client_id: config.clientId, client_secret: config.clientSecret, redirect_uri: config.redirectUri, grant_type: 'authorization_code' }) });
  const result = await response.json().catch(() => ({}));
  if (!response.ok || !result.refresh_token) throw new DriveError('DRIVE_CONNECT_FAILED');
  if (!String(result.scope ?? '').split(' ').includes(SCOPE)) {
    await revokeToken(result.refresh_token);
    throw new DriveError('DRIVE_SCOPE_MISSING');
  }
  // The ID token came straight from Google's token endpoint over TLS, so its
  // claims are trusted without a separate signature check (OIDC §3.1.3.7).
  let email = '';
  try { email = JSON.parse(new TextDecoder().decode(unb64(result.id_token.split('.')[1]))).email ?? ''; } catch { /* optional */ }
  return { refreshToken: result.refresh_token as string, email: String(email).slice(0, 320) };
}

export async function accessToken(config: Config, refreshToken: string) {
  const response = await google('https://oauth2.googleapis.com/token', { method: 'POST', body: new URLSearchParams({
    refresh_token: refreshToken, client_id: config.clientId, client_secret: config.clientSecret, grant_type: 'refresh_token' }) });
  const result = await response.json().catch(() => ({}));
  if (response.status === 400 || response.status === 401) {
    if (['invalid_grant', 'unauthorized_client', 'invalid_client'].includes(result.error)) throw new DriveError('DRIVE_AUTH_REVOKED');
  }
  if (!response.ok || !result.access_token) throw new DriveError('DRIVE_UNAVAILABLE');
  return result.access_token as string;
}

export async function revokeToken(token: string) {
  try { await fetch('https://oauth2.googleapis.com/revoke', { method: 'POST', body: new URLSearchParams({ token }), signal: AbortSignal.timeout(10000) }); }
  catch { /* The stored token is deleted regardless. */ }
}

export async function failure(response: Response): Promise<never> {
  const result = await response.json().catch(() => ({}));
  const reasons: string[] = [...(result.error?.errors ?? []).map((e: any) => e.reason),
    ...(result.error?.details ?? []).map((d: any) => d.reason)].filter(Boolean);
  const message = String(result.error?.message ?? '').slice(0, 300);
  // Google's reason is the only clue to an unexpected refusal; it never contains tokens.
  console.error('Google Drive refused a backup request', JSON.stringify({ status: response.status, reasons, message }));
  if (response.status === 401) throw new DriveError('DRIVE_AUTH_REVOKED');
  if (reasons.some(r => ['accessNotConfigured', 'SERVICE_DISABLED'].includes(r)) || /has not been used in project|is disabled/i.test(message)) {
    throw new DriveError('DRIVE_API_DISABLED');
  }
  if (reasons.some(r => ['insufficientPermissions', 'ACCESS_TOKEN_SCOPE_INSUFFICIENT', 'insufficientScopes'].includes(r))) {
    throw new DriveError('DRIVE_AUTH_REVOKED');
  }
  if (reasons.includes('storageQuotaExceeded') || reasons.includes('quotaExceeded')) throw new DriveError('DRIVE_QUOTA_EXCEEDED');
  if (response.status === 429 || response.status >= 500) throw new DriveError('DRIVE_UNAVAILABLE');
  throw new DriveError('DRIVE_UPLOAD_FAILED');
}

/** Reuses the backup folder, recreating it when the admin deleted or trashed it. */
export async function ensureFolder(token: string, folderId: string | null, name: string) {
  const auth = { Authorization: `Bearer ${token}` };
  if (folderId) {
    const response = await google(`https://www.googleapis.com/drive/v3/files/${encodeURIComponent(folderId)}?fields=id,trashed`, { headers: auth });
    if (response.ok && !(await response.json()).trashed) return folderId;
    if (response.status !== 404 && !response.ok) await failure(response);
  }
  const response = await google('https://www.googleapis.com/drive/v3/files?fields=id', { method: 'POST',
    headers: { ...auth, 'Content-Type': 'application/json' }, body: JSON.stringify({ name, mimeType: FOLDER }) });
  if (!response.ok) await failure(response);
  return (await response.json()).id as string;
}

/** Resumable upload: one session request, then the whole file in one PUT. */
export async function uploadFile(token: string, folderId: string, name: string, data: Uint8Array<ArrayBuffer>, companyId: string) {
  const session = await google('https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,size', {
    method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json; charset=UTF-8',
      'X-Upload-Content-Type': 'application/zip', 'X-Upload-Content-Length': String(data.length) },
    body: JSON.stringify({ name, parents: [folderId], mimeType: 'application/zip',
      description: 'TPC Accounts company backup', appProperties: { tpcBackup: '1', tpcCompany: companyId } }) });
  if (!session.ok) await failure(session);
  const location = session.headers.get('Location');
  if (!location || !/^https:\/\/[a-z0-9.-]+\.googleapis\.com\//.test(location)) {
    console.error('Google Drive returned no upload session', JSON.stringify({ status: session.status, location: location?.slice(0, 80) ?? null }));
    throw new DriveError('DRIVE_UPLOAD_FAILED');
  }
  const response = await google(location, { method: 'PUT', headers: { 'Content-Type': 'application/zip' }, body: data });
  if (!response.ok) await failure(response);
  return (await response.json()).id as string;
}

/** Moves backups beyond the retention count to the Drive trash (recoverable for 30 days). */
export async function pruneBackups(token: string, folderId: string, companyId: string, keep: number) {
  if (!keep) return 0;
  const q = `'${folderId.replace(/[^A-Za-z0-9_-]/g, '')}' in parents and trashed=false and ` +
    `appProperties has { key='tpcBackup' and value='1' } and appProperties has { key='tpcCompany' and value='${companyId}' }`;
  const files: any[] = [];
  let page = '';
  do {
    const url = new URL('https://www.googleapis.com/drive/v3/files');
    url.search = new URLSearchParams({ q, fields: 'nextPageToken,files(id,createdTime)', pageSize: '200', ...(page ? { pageToken: page } : {}) }).toString();
    const response = await google(url.toString(), { headers: { Authorization: `Bearer ${token}` } });
    if (!response.ok) await failure(response);
    const result = await response.json();
    files.push(...result.files);
    page = result.nextPageToken ?? '';
  } while (page && files.length < 2000);
  let trashed = 0;
  for (const file of backupsToPrune(files, keep)) {
    const response = await google(`https://www.googleapis.com/drive/v3/files/${encodeURIComponent(file.id)}`, { method: 'PATCH',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ trashed: true }) });
    if (response.ok) trashed++;
  }
  return trashed;
}

/** Downloads a backup this app uploaded (drive.file can read its own files). */
export async function downloadFile(token: string, fileId: string) {
  if (!/^[A-Za-z0-9_-]{10,200}$/.test(fileId)) throw new DriveError('RESTORE_FILE_MISSING');
  const response = await google(`https://www.googleapis.com/drive/v3/files/${fileId}?alt=media`, { headers: { Authorization: `Bearer ${token}` } });
  if (response.status === 404) throw new DriveError('RESTORE_FILE_MISSING');
  if (!response.ok) await failure(response);
  return new Uint8Array(await response.arrayBuffer());
}
