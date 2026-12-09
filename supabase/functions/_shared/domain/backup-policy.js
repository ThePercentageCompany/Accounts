import { ApiError, requireThat } from './errors.js';

/** Monthly Google Drive backup rules shared by the API and the worker. */
export const BACKUP_DEFAULTS = Object.freeze({ enabled: false, dayOfMonth: 1, hour: 2, retention: 12, includeDocuments: false });
export const RETENTION_CHOICES = Object.freeze([0, 3, 6, 12, 24, 36]);
/** A run still RUNNING after this long crashed or timed out. */
export const STALE_RUN_MS = 20 * 60 * 1000;
export const MAX_DOCUMENT_BYTES = 80 * 1024 * 1024;

const MESSAGES = {
  DRIVE_AUTH_REVOKED: 'Google Drive access was removed or expired. Reconnect Google Drive.',
  DRIVE_QUOTA_EXCEEDED: 'Google Drive is full. Free up space, then back up again.',
  DRIVE_API_DISABLED: 'The Google Drive API is turned off in your Google Cloud project. Turn it on (APIs & Services → Library → Google Drive API → Enable), wait 2 minutes, then back up again.',
  DRIVE_UPLOAD_FAILED: 'Google Drive rejected the upload. Try again later.',
  DRIVE_UNAVAILABLE: 'Google Drive could not be reached. The backup will retry.',
  DRIVE_NOT_CONNECTED: 'Connect Google Drive before backing up.',
  DRIVE_LINK_BROKEN: 'The Drive link stopped working (the script was deleted, changed or redeployed). Connect Google Drive again.',
  DRIVE_LINK_ACCESS: 'The Drive link asks Google to sign in. Redeploy the script with "Who has access" set to "Anyone", then paste the new link.',
  DRIVE_LINK_TOO_LARGE: 'This backup is larger than a Drive link can carry (30 MB). Turn off "Include documents" or connect with Google sign-in.',
  DRIVE_LINK_INVALID: 'That is not a Google Apps Script web app link. It should look like https://script.google.com/macros/s/…/exec',
  BACKUP_EXPORT_FAILED: 'Company data could not be exported. The backup will retry.',
  BACKUP_TIMED_OUT: 'The backup stopped before finishing. Try again.',
  RESTORE_INVALID_FILE: 'This file is not a TPC Accounts backup.',
  RESTORE_UNSUPPORTED_VERSION: 'This backup was made by a newer version of TPC Accounts.',
  RESTORE_WRONG_COMPANY: 'This backup belongs to a different company. Open that company to restore it.',
  RESTORE_CORRUPT: 'The backup file is damaged (checksum mismatch). Choose another backup.',
  RESTORE_TOO_LARGE: 'This backup is too large to restore here.',
  RESTORE_FILE_MISSING: 'The backup file could not be found. It may have been deleted from Google Drive.',
  RESTORE_EXPIRED: 'This restore was not confirmed within an hour. Start again.',
  RESTORE_TIMED_OUT: 'The restore stopped before finishing. Nothing was changed.',
  RESTORE_INCOMPATIBLE: 'The backup could not be applied to the current data. Nothing was changed.',
  RESTORE_STATE_CHANGED: 'This restore changed in another window. Start again.',
};
export const backupErrorMessage = (code) => code ? MESSAGES[code] ?? 'The backup failed. Try again later.' : null;

/** A restore must be confirmed within this window after its preview. */
export const RESTORE_CONFIRM_MS = 60 * 60 * 1000;
/** Pre-restore safety copies allow undoing a restore for this long. */
export const RESTORE_UNDO_MS = 30 * 24 * 60 * 60 * 1000;
export const RESTORE_STALE_MS = 20 * 60 * 1000;

/** Public restore state; abandoned or crashed restores are reported as such. */
export function restoreView(row, now) {
  const age = now - Date.parse(row.updated_at ?? row.created_at);
  let status = row.status, errorCode = row.error_code ?? null;
  if (['PREPARING', 'APPLYING'].includes(status) && age > RESTORE_STALE_MS) {
    status = 'FAILED'; errorCode = 'RESTORE_TIMED_OUT';
  } else if (['UPLOADING', 'READY'].includes(status) && now - Date.parse(row.created_at) > RESTORE_CONFIRM_MS) {
    status = 'FAILED'; errorCode = 'RESTORE_EXPIRED';
  }
  const failed = status === 'FAILED';
  return { id: row.id, source: row.source, status, backupCreatedAt: row.backup_created_at ?? null,
    preview: status === 'READY' ? row.preview ?? null : null, summary: row.summary ?? null,
    createdAt: row.created_at, appliedAt: row.applied_at ?? null,
    expiresAt: status === 'READY' ? new Date(Date.parse(row.created_at) + RESTORE_CONFIRM_MS).toISOString() : null,
    errorCode: failed ? errorCode ?? 'RESTORE_INCOMPATIBLE' : null,
    errorMessage: failed ? backupErrorMessage(errorCode ?? 'RESTORE_INCOMPATIBLE') : null };
}

/** The confirmation an admin types must name the company, ignoring case and spacing. */
export const restoreConfirmed = (typed, companyName) =>
  typeof typed === 'string' && typed.trim().replace(/\s+/g, ' ').toLowerCase() === String(companyName ?? '').trim().replace(/\s+/g, ' ').toLowerCase() && typed.trim() !== '';

/** Validates an admin's schedule update; omitted fields keep current values. */
export function backupSettingsInput(input, current = BACKUP_DEFAULTS) {
  requireThat(input && typeof input === 'object' && !Array.isArray(input), 400, 'INVALID_BACKUP_SETTINGS', 'Supply backup settings.');
  const allowed = ['enabled', 'dayOfMonth', 'hour', 'retention', 'includeDocuments'];
  requireThat(Object.keys(input).every(k => allowed.includes(k)), 400, 'INVALID_BACKUP_SETTINGS', 'Unknown backup setting.');
  const next = { ...BACKUP_DEFAULTS, ...current, ...input };
  const integer = (v, min, max) => Number.isSafeInteger(v) && v >= min && v <= max;
  if (typeof next.enabled !== 'boolean' || typeof next.includeDocuments !== 'boolean')
    throw new ApiError(400, 'INVALID_BACKUP_SETTINGS', 'Use on or off for backup switches.');
  requireThat(integer(next.dayOfMonth, 1, 28), 400, 'INVALID_BACKUP_SETTINGS', 'Choose a backup day between 1 and 28.');
  requireThat(integer(next.hour, 0, 23), 400, 'INVALID_BACKUP_SETTINGS', 'Choose a backup hour between 0 and 23.');
  requireThat(RETENTION_CHOICES.includes(next.retention), 400, 'INVALID_BACKUP_SETTINGS', 'Choose how many backups to keep.');
  return Object.fromEntries(allowed.map(k => [k, next[k]]));
}

/** Calendar parts of an instant in an IANA time zone. */
export function localParts(date, timeZone) {
  const parts = Object.fromEntries(new Intl.DateTimeFormat('en-US', { timeZone, hourCycle: 'h23',
    year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' })
    .formatToParts(date).filter(p => p.type !== 'literal').map(p => [p.type, Number(p.value)]));
  return { year: parts.year, month: parts.month, day: parts.day, hour: parts.hour % 24, minute: parts.minute, second: parts.second };
}

/** The UTC instant of a wall-clock time in a time zone (DST-safe for whole hours). */
export function zonedTime(year, month, day, hour, timeZone) {
  const target = Date.UTC(year, month - 1, day, hour);
  let guess = target;
  for (let i = 0; i < 3; i++) {
    const p = localParts(new Date(guess), timeZone);
    const shown = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second);
    if (shown === target) break;
    guess += target - shown;
  }
  return new Date(guess);
}

export const backupPeriod = (now, timeZone) => {
  const p = localParts(now, timeZone);
  return `${p.year}-${String(p.month).padStart(2, '0')}`;
};

/**
 * When the next scheduled backup runs. A month's backup is due from its day
 * and hour until it succeeds, so a missed or newly enabled month catches up.
 */
export function nextBackup(settings, state, now, timeZone) {
  if (!settings.enabled || !state.connected || state.connectionStatus !== 'CONNECTED') return { nextRunAt: null, dueNow: false };
  const p = localParts(now, timeZone);
  const period = backupPeriod(now, timeZone);
  const reached = p.day > settings.dayOfMonth || (p.day === settings.dayOfMonth && p.hour >= settings.hour);
  if (state.lastSuccessPeriod !== period && reached) return { nextRunAt: now.toISOString(), dueNow: true };
  const later = state.lastSuccessPeriod === period;
  const year = later && p.month === 12 ? p.year + 1 : p.year;
  const month = later ? (p.month % 12) + 1 : p.month;
  return { nextRunAt: zonedTime(year, month, settings.dayOfMonth, settings.hour, timeZone).toISOString(), dueNow: false };
}

/** Backups beyond the newest `keep` (0 keeps everything). */
export function backupsToPrune(files, keep) {
  if (!keep) return [];
  return [...files].sort((a, b) => String(b.createdTime).localeCompare(String(a.createdTime))).slice(keep);
}

export function backupFileName(companyName, now, timeZone) {
  const p = localParts(now, timeZone);
  const two = (n) => String(n).padStart(2, '0');
  const slug = String(companyName ?? '').normalize('NFKD').replace(/[^A-Za-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 60) || 'Company';
  return `TPC-Backup_${slug}_${p.year}-${two(p.month)}-${two(p.day)}_${two(p.hour)}${two(p.minute)}.zip`;
}

/** Public run history row; stale RUNNING rows are reported as timed out. */
export function runView(run, now) {
  const stale = run.status === 'RUNNING' && now - Date.parse(run.started_at) > STALE_RUN_MS;
  const status = stale ? 'FAILED' : run.status;
  const errorCode = stale ? 'BACKUP_TIMED_OUT' : run.error_code ?? null;
  return { id: run.id, trigger: run.trigger, status, period: run.period ?? null,
    startedAt: run.started_at, finishedAt: run.finished_at ?? null, fileName: run.file_name ?? null,
    fileUrl: run.drive_file_id ? `https://drive.google.com/file/d/${encodeURIComponent(run.drive_file_id)}/view` : null,
    sizeBytes: run.size_bytes == null ? null : Number(run.size_bytes), recordCount: run.record_count ?? null,
    errorCode, errorMessage: backupErrorMessage(errorCode) };
}
