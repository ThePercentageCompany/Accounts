import test from 'node:test';
import assert from 'node:assert/strict';
import { backupSettingsInput, nextBackup, zonedTime, backupPeriod, backupsToPrune, backupFileName, runView, BACKUP_DEFAULTS, restoreView, restoreConfirmed }
  from '../../_shared/domain/backup-policy.js';

const connected = { connected: true, connectionStatus: 'CONNECTED', lastSuccessPeriod: null };
const settings = { ...BACKUP_DEFAULTS, enabled: true, dayOfMonth: 5, hour: 2 };

test('settings validation keeps current values and rejects invalid schedules', () => {
  assert.deepEqual(backupSettingsInput({ enabled: true }, { ...BACKUP_DEFAULTS, hour: 7 }),
    { enabled: true, dayOfMonth: 1, hour: 7, retention: 12, includeDocuments: false });
  for (const bad of [{ dayOfMonth: 29 }, { dayOfMonth: 0 }, { hour: 24 }, { hour: 1.5 }, { retention: 5 },
    { enabled: 'yes' }, { includeDocuments: 1 }, { token: 'x' }]) {
    assert.throws(() => backupSettingsInput(bad), e => e.code === 'INVALID_BACKUP_SETTINGS', JSON.stringify(bad));
  }
  assert.throws(() => backupSettingsInput(null), e => e.code === 'INVALID_BACKUP_SETTINGS');
});

test('zoned wall-clock times convert to UTC', () => {
  assert.equal(zonedTime(2027, 1, 5, 2, 'Asia/Dubai').toISOString(), '2027-01-04T22:00:00.000Z');
  assert.equal(zonedTime(2027, 7, 5, 2, 'America/New_York').toISOString(), '2027-07-05T06:00:00.000Z');
  assert.equal(zonedTime(2027, 1, 5, 2, 'America/New_York').toISOString(), '2027-01-05T07:00:00.000Z');
  assert.equal(backupPeriod(new Date('2026-12-31T21:00:00Z'), 'Asia/Dubai'), '2027-01');
});

test('next backup is this month before the scheduled time and next month after success', () => {
  const before = new Date('2026-12-04T10:00:00Z');
  assert.deepEqual(nextBackup(settings, connected, before, 'Asia/Dubai'), { nextRunAt: '2026-12-04T22:00:00.000Z', dueNow: false });
  const after = new Date('2026-12-06T10:00:00Z');
  assert.equal(nextBackup(settings, connected, after, 'Asia/Dubai').dueNow, true);
  assert.deepEqual(nextBackup(settings, { ...connected, lastSuccessPeriod: '2026-12' }, after, 'Asia/Dubai'),
    { nextRunAt: '2027-01-04T22:00:00.000Z', dueNow: false });
});

test('no schedule while disabled, disconnected or awaiting reconnection', () => {
  const now = new Date('2026-12-06T10:00:00Z');
  assert.equal(nextBackup({ ...settings, enabled: false }, connected, now, 'UTC').nextRunAt, null);
  assert.equal(nextBackup(settings, { ...connected, connected: false }, now, 'UTC').nextRunAt, null);
  assert.equal(nextBackup(settings, { ...connected, connectionStatus: 'RECONNECT_REQUIRED' }, now, 'UTC').nextRunAt, null);
});

test('retention keeps the newest backups', () => {
  const files = [{ id: 'a', createdTime: '2026-01-01T00:00:00Z' }, { id: 'c', createdTime: '2026-03-01T00:00:00Z' },
    { id: 'b', createdTime: '2026-02-01T00:00:00Z' }];
  assert.deepEqual(backupsToPrune(files, 2).map(f => f.id), ['a']);
  assert.deepEqual(backupsToPrune(files, 0), []);
  assert.deepEqual(backupsToPrune(files, 5), []);
});

test('file names are safe and dated in the workspace time zone', () => {
  assert.equal(backupFileName('Acme / Café LLC', new Date('2026-12-31T21:05:00Z'), 'Asia/Dubai'),
    'TPC-Backup_Acme-Cafe-LLC_2027-01-01_0105.zip');
  assert.equal(backupFileName('', new Date('2026-01-01T00:00:00Z'), 'UTC'), 'TPC-Backup_Company_2026-01-01_0000.zip');
});

test('stale running backups are reported as timed out', () => {
  const run = { id: 'r', trigger: 'MANUAL', status: 'RUNNING', started_at: '2026-12-06T10:00:00Z' };
  assert.equal(runView(run, Date.parse('2026-12-06T10:05:00Z')).status, 'RUNNING');
  const stale = runView(run, Date.parse('2026-12-06T11:00:00Z'));
  assert.equal(stale.status, 'FAILED');
  assert.equal(stale.errorCode, 'BACKUP_TIMED_OUT');
  assert.equal(runView({ ...run, status: 'SUCCEEDED', drive_file_id: 'f1', size_bytes: '42' }, 0).fileUrl,
    'https://drive.google.com/file/d/f1/view');
});

test('restores expire when unconfirmed and report crashes as nothing changed', () => {
  const at = (iso) => Date.parse(iso);
  const ready = { id: 'r', source: 'DRIVE', status: 'READY', created_at: '2026-12-06T10:00:00Z', updated_at: '2026-12-06T10:01:00Z', preview: { totals: {} } };
  assert.equal(restoreView(ready, at('2026-12-06T10:30:00Z')).status, 'READY');
  assert.equal(restoreView(ready, at('2026-12-06T10:30:00Z')).expiresAt, '2026-12-06T11:00:00.000Z');
  const expired = restoreView(ready, at('2026-12-06T11:01:00Z'));
  assert.equal(expired.status, 'FAILED');
  assert.equal(expired.errorCode, 'RESTORE_EXPIRED');
  assert.equal(expired.preview, null);
  const crashed = restoreView({ ...ready, status: 'APPLYING' }, at('2026-12-06T10:30:00Z'));
  assert.equal(crashed.errorCode, 'RESTORE_TIMED_OUT');
  assert.match(crashed.errorMessage, /Nothing was changed/);
});

test('restore confirmation must name the company', () => {
  assert.equal(restoreConfirmed('  acme   llc ', 'Acme LLC'), true);
  assert.equal(restoreConfirmed('Acme', 'Acme LLC'), false);
  assert.equal(restoreConfirmed('', ''), false);
  assert.equal(restoreConfirmed(undefined, 'Acme LLC'), false);
});
