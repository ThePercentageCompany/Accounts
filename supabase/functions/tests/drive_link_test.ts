// deno-lint-ignore-file no-explicit-any
import { assert, assertEquals, assertRejects } from 'jsr:@std/assert@1';
import { DriveError, sealToken } from '../_shared/google-drive.ts';
import { scriptSource, callScript, openDrive, validScriptUrl, validLinkSecret, newLinkSecret, toBase64, fromBase64,
  LINK_MAX_BYTES } from '../_shared/drive-link.ts';

const URL_ = 'https://script.google.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec';
const ECHO = 'https://script.googleusercontent.com/macros/echo?user_content_key=abc';
const code = async (promise: Promise<unknown>) => {
  try { await promise; return 'OK'; } catch (e) { return e instanceof DriveError ? e.code : String(e); }
};

/** Runs the generated Apps Script against an in-memory Drive. */
function appsScript(source: string, email = 'owner@gmail.com') {
  const files: any[] = [], folders: any[] = [], props: Record<string, string> = {};
  let clock = 0;
  const folder = (name: string) => {
    const f: any = { id: `folder${folders.length}xx`, name, trashed: false, getId: () => f.id, isTrashed: () => f.trashed,
      createFile: (blob: any) => {
        const file: any = { id: `file${files.length}xxxxx`, name: blob.name, bytes: blob.bytes, created: ++clock, trashed: false, parent: f.id,
          getId: () => file.id, getName: () => file.name, getDateCreated: () => file.created, getSize: () => file.bytes.length,
          setDescription: () => file, setTrashed: (v: boolean) => { file.trashed = v; }, isTrashed: () => file.trashed,
          getParents: () => { let done = false; return { hasNext: () => !done, next: () => { done = true; return { getId: () => file.parent }; } }; },
          getBlob: () => ({ getBytes: () => file.bytes }) };
        files.push(file);
        return file;
      },
      getFiles: () => { const list = files.filter(x => x.parent === f.id && !x.trashed); let i = 0; return { hasNext: () => i < list.length, next: () => list[i++] }; } };
    folders.push(f);
    return f;
  };
  const globals = {
    ContentService: { MimeType: { JSON: 'json' }, createTextOutput: (text: string) => ({ setMimeType: () => text }) },
    PropertiesService: { getScriptProperties: () => ({ getProperty: (k: string) => props[k] ?? null, setProperty: (k: string, v: string) => { props[k] = v; } }) },
    DriveApp: { createFolder: folder, getFolderById: (id: string) => folders.find(f => f.id === id) ?? (() => { throw new Error('missing'); })(),
      getFileById: (id: string) => files.find(f => f.id === id) ?? (() => { throw new Error('missing'); })() },
    Session: { getEffectiveUser: () => ({ getEmail: () => email }) },
    Utilities: { newBlob: (bytes: number[], _type: string, name: string) => ({ bytes, name }),
      base64Decode: (s: string) => [...fromBase64(s)], base64Encode: (b: number[]) => toBase64(Uint8Array.from(b)) },
  };
  const doPost = new Function(...Object.keys(globals), `${source}\nreturn doPost;`)(...Object.values(globals));
  return { files, folders, post: (body: any) => JSON.parse(doPost({ postData: { contents: JSON.stringify(body) } })) };
}

Deno.test('link URLs and secrets are validated', () => {
  assert(validScriptUrl(URL_));
  assert(validScriptUrl('https://script.google.com/a/macros/acme.com/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec'));
  for (const bad of ['http://script.google.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec',
    'https://script.google.com.evil.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec',
    'https://script.google.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/dev', 'https://drive.google.com/x']) assert(!validScriptUrl(bad), bad);
  const secret = newLinkSecret();
  assert(validLinkSecret(secret) && !validLinkSecret('short') && newLinkSecret() !== secret);
  const big = Uint8Array.from({ length: 100000 }, (_, i) => (i * 7919) % 256);
  assertEquals(fromBase64(toBase64(big)), big);
});

Deno.test('the generated Apps Script saves, prunes and returns backups from its own folder only', () => {
  const secret = newLinkSecret();
  const script = appsScript(scriptSource("Acme 'LLC'\nEvil", secret));
  assertEquals(script.post({ secret: 'wrong', action: 'ping' }), { ok: false, error: 'UNAUTHORIZED' });
  const ping = script.post({ secret, action: 'ping' });
  assert(ping.ok && ping.email === 'owner@gmail.com' && ping.version === 1);
  assertEquals(script.folders[0].name, "TPC Accounts Backups - Acme 'LLC'\nEvil");

  const ids: string[] = [];
  for (let i = 0; i < 4; i++) {
    const r = script.post({ secret, action: 'upload', name: `TPC-Backup_Acme_${i}.zip`, keep: 2, data: toBase64(new Uint8Array([i, 1, 2])) });
    assert(r.ok && r.folderId === ping.folderId && r.size === 3);
    ids.push(r.id);
  }
  assertEquals(script.files.filter(f => !f.trashed).map(f => f.name), ['TPC-Backup_Acme_2.zip', 'TPC-Backup_Acme_3.zip']);
  assertEquals([...fromBase64(script.post({ secret, action: 'download', id: ids[3] }).data)], [3, 1, 2]);
  assertEquals(script.post({ secret, action: 'download', id: ids[0] }), { ok: false, error: 'NOT_FOUND' }, 'Trashed backups are not served.');
  assertEquals(script.post({ secret, action: 'download', id: 'nope' }), { ok: false, error: 'NOT_FOUND' });
  // Files outside the backup folder are never served.
  const other = script.folders[0].createFile({ name: 'private.pdf', bytes: [9] });
  other.parent = 'elsewhere';
  assertEquals(script.post({ secret, action: 'download', id: other.id }), { ok: false, error: 'NOT_FOUND' });
});

Deno.test('callScript follows the Apps Script redirect and maps failures', async () => {
  const original = globalThis.fetch;
  let mode = 'ok';
  const seen: { url: string; method: string; body?: any }[] = [];
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input);
    seen.push({ url, method: init.method ?? 'GET', body: init.body ? JSON.parse(init.body) : undefined });
    if (url === URL_) {
      if (mode === 'deleted') return new Response('Not found', { status: 404 });
      return new Response(null, { status: 302, headers: { Location:
        mode === 'private' ? 'https://accounts.google.com/ServiceLogin?continue=x' : mode === 'evil' ? 'https://evil.example/x' : ECHO } });
    }
    if (mode === 'html') return new Response('<html>Sign in</html>', { status: 200 });
    if (mode === 'wrong') return Response.json({ ok: false, error: 'UNAUTHORIZED' });
    if (mode === 'full') return Response.json({ ok: false, error: 'Exception: Drive storage quota has been exceeded' });
    return Response.json({ ok: true, email: 'a@b.c', folderId: 'folder123' });
  }) as typeof fetch;
  try {
    const result = await callScript(URL_, 's'.repeat(43), { action: 'ping' });
    assertEquals(result.folderId, 'folder123');
    assertEquals(seen.map(s => s.method), ['POST', 'GET']);
    assertEquals(seen[0].body.secret, 's'.repeat(43));
    const expect: Record<string, string> = { private: 'DRIVE_LINK_ACCESS', deleted: 'DRIVE_LINK_BROKEN', html: 'DRIVE_LINK_BROKEN',
      wrong: 'DRIVE_LINK_BROKEN', full: 'DRIVE_QUOTA_EXCEEDED', evil: 'DRIVE_LINK_BROKEN' };
    for (const [m, expected] of Object.entries(expect)) { mode = m; assertEquals(await code(callScript(URL_, 'x', { action: 'ping' })), expected, m); }
    assertEquals(await code(callScript('https://example.com/exec', 'x', {})), 'DRIVE_LINK_INVALID');
    assertEquals(seen.filter(s => s.url.includes('evil')).length, 0, 'Redirects outside Google are not followed.');
  } finally { globalThis.fetch = original; }
});

Deno.test('a Drive link connection uploads with retention and downloads for restore', async () => {
  Deno.env.set('BACKUP_TOKEN_KEY', 'k'.repeat(40));
  const secret = newLinkSecret();
  const script = appsScript(scriptSource('Acme', secret));
  const original = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    if (String(input) === URL_) { (globalThis as any).lastBody = init.body; return new Response(null, { status: 302, headers: { Location: ECHO } }); }
    return Response.json(script.post(JSON.parse((globalThis as any).lastBody)));
  }) as typeof fetch;
  try {
    const settings = { provider: 'SCRIPT', script_url: URL_, refresh_token: await sealToken({ secret: 'k'.repeat(40) }, secret),
      connection_status: 'CONNECTED', retention: 1, folder_id: null };
    const drive = await openDrive(settings, 'Acme');
    const first = await drive.upload('TPC-Backup_a.zip', new Uint8Array([1]) as Uint8Array<ArrayBuffer>, 'c'.repeat(43));
    const second = await drive.upload('TPC-Backup_b.zip', new Uint8Array([2, 2]) as Uint8Array<ArrayBuffer>, 'c'.repeat(43));
    assert(first.folderId && first.folderId === second.folderId);
    assertEquals(script.files.filter(f => !f.trashed).length, 1, 'Retention keeps one backup.');
    assertEquals([...await drive.download(second.fileId)], [2, 2]);
    assertEquals(await code(drive.download(first.fileId)), 'RESTORE_FILE_MISSING');
    assertEquals(await code(drive.upload('big.zip', new Uint8Array(LINK_MAX_BYTES + 1) as Uint8Array<ArrayBuffer>, 'x')), 'DRIVE_LINK_TOO_LARGE');
    await assertRejects(() => openDrive({ ...settings, connection_status: 'RECONNECT_REQUIRED' }, 'Acme'));
  } finally { globalThis.fetch = original; Deno.env.delete('BACKUP_TOKEN_KEY'); }
});

Deno.test('Google refusals name their cause', async () => {
  const { failure } = await import('../_shared/google-drive.ts');
  const error = console.error;
  console.error = () => {};
  try {
    const refuse = (status: number, body: unknown) => code(failure(Response.json(body, { status })));
    assertEquals(await refuse(403, { error: { message: 'Google Drive API has not been used in project 123 before or it is disabled.',
      errors: [{ reason: 'accessNotConfigured' }], details: [{ reason: 'SERVICE_DISABLED' }] } }), 'DRIVE_API_DISABLED');
    assertEquals(await refuse(403, { error: { errors: [{ reason: 'insufficientPermissions' }] } }), 'DRIVE_AUTH_REVOKED');
    assertEquals(await refuse(403, { error: { errors: [{ reason: 'storageQuotaExceeded' }] } }), 'DRIVE_QUOTA_EXCEEDED');
    assertEquals(await refuse(401, {}), 'DRIVE_AUTH_REVOKED');
    assertEquals(await refuse(503, {}), 'DRIVE_UNAVAILABLE');
    assertEquals(await refuse(400, { error: { message: 'Bad request' } }), 'DRIVE_UPLOAD_FAILED');
  } finally { console.error = error; }
});
