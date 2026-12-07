// deno-lint-ignore-file no-explicit-any
import { assert, assertEquals } from 'jsr:@std/assert@1';
import { unzipSync, strFromU8 } from 'npm:fflate@0.8.2';
import { buildBackup } from '../_shared/backup.ts';
import { oauthConfig, sealToken, openToken, signState, verifyState } from '../_shared/google-drive.ts';

const COMPANY = 'c'.repeat(43);

/** Minimal stand-in for the service-role Supabase client used by exports. */
function fakeDb(records: any[], tasks: any[] = []) {
  const query = (rows: any) => {
    const chain: any = { select: () => chain, eq: () => chain, is: () => chain,
      single: async () => ({ data: rows, error: null }), then: (ok: any) => ok({ data: rows, error: null }) };
    return chain;
  };
  return {
    from: (table: string) => query(table === 'companies'
      ? { id: COMPANY, name: 'Acme LLC', time_zone: 'Asia/Dubai', configuration: { documents: { d1: { documentId: 'd1', name: 'logo.png', path: 'x/d1', status: 'ACTIVE' } } } }
      : table === 'company_memberships' ? [{ role: 'ADMIN', status: 'ACTIVE' }] : []),
    rpc: async (name: string, args: any) => {
      if (name === 'drive_backup_records_page') {
        const after = records.filter(r => r.section > args.p_section || (r.section === args.p_section && r.ordinal > args.p_ordinal));
        return { data: after.slice(0, args.p_limit), error: null };
      }
      return { data: args.p_table === 'tasks' ? tasks.filter(t => t.ordinal > args.p_ordinal).slice(0, args.p_limit) : [], error: null };
    },
    storage: { from: () => ({ download: async () => ({ data: new Blob([new Uint8Array([1, 2, 3])]), error: null }) }) },
  };
}

Deno.test('backup ZIP holds manifest, every section page and optional documents', async () => {
  const records = [
    ...Array.from({ length: 1500 }, (_, i) => ({ section: 'Invoices', record_id: `i${i}`, ordinal: i + 1, version: 1, deleted: false, updated_at: 'now', payload: { n: i } })),
    { section: 'Customers', record_id: 'k1', ordinal: 1, version: 2, deleted: true, updated_at: 'now', payload: { name: 'Old' } },
  ].sort((a, b) => a.section.localeCompare(b.section) || a.ordinal - b.ordinal);
  const db = fakeDb(records, [{ record_id: 't1', ordinal: 1, deleted: false, payload: { title: 'Task' } }]);
  const result = await buildBackup(db, COMPANY, { includeDocuments: true, trigger: 'MANUAL', now: new Date('2026-12-06T10:00:00Z') });
  const files = unzipSync(result.bytes);
  const manifest = JSON.parse(strFromU8(files['manifest.json']));
  assertEquals(manifest.format, 'tpc-company-backup');
  assertEquals(manifest.counts, { Customers: 1, Invoices: 1500, 'tasks/tasks': 1, 'tasks/task_comments': 0, 'tasks/task_activity': 0 });
  assertEquals(result.recordCount, 1502);
  assertEquals(JSON.parse(strFromU8(files['records/Invoices.json'])).length, 1500);
  assertEquals(JSON.parse(strFromU8(files['records/Customers.json']))[0].deleted, true);
  assertEquals([...files['documents/d1_logo.png']], [1, 2, 3]);
  assertEquals(manifest.documents.included, 1);
  assert(manifest.checksums['company.json'].length === 64);
  assertEquals(result.fileName, 'TPC-Backup_Acme-LLC_2026-12-06_1400.zip');
});

Deno.test('refresh tokens are sealed and OAuth state is signed and expiring', async () => {
  Deno.env.set('GOOGLE_OAUTH_CLIENT_ID', 'client');
  Deno.env.set('GOOGLE_OAUTH_CLIENT_SECRET', 'secret');
  Deno.env.set('BACKUP_TOKEN_KEY', 'k'.repeat(40));
  Deno.env.set('SUPABASE_URL', 'https://example.supabase.co');
  const config = oauthConfig()!;
  assertEquals(config.redirectUri, 'https://example.supabase.co/functions/v1/api/v1/backup/google/callback');
  const sealed = await sealToken(config, '1//refresh-token');
  assert(!sealed.includes('refresh-token'));
  assertEquals(await openToken(config, sealed), '1//refresh-token');
  const state = await signState(config, { companyId: COMPANY, userId: '00000000-0000-4000-8000-000000000000' });
  assertEquals((await verifyState(config, state))?.companyId, COMPANY);
  const [payload, signature] = state.split('.');
  assertEquals(await verifyState(config, `${payload}x.${signature}`), null);
  assertEquals(await verifyState(config, `${payload}.${signature.slice(1)}A`), null);
  Deno.env.set('BACKUP_TOKEN_KEY', 'z'.repeat(40));
  assertEquals(await verifyState(oauthConfig()!, state), null);
  Deno.env.set('BACKUP_TOKEN_KEY', 'short');
  assertEquals(oauthConfig(), null);
});

Deno.test('restore accepts its own backups and rejects tampered, foreign or unknown files', async () => {
  const { parseBackup } = await import('../_shared/backup-restore.ts');
  const { zipSync, strToU8 } = await import('npm:fflate@0.8.2');
  const records = [{ section: 'CompanyProfile', record_id: 'company', ordinal: 1, version: 1, deleted: false, updated_at: 'now',
    payload: { companyId: COMPANY, recordId: 'company' } }];
  const { bytes } = await buildBackup(fakeDb(records), COMPANY, { includeDocuments: true, trigger: 'MANUAL' });
  const parsed = await parseBackup(bytes, COMPANY);
  assertEquals(parsed.rows, [{ section: 'CompanyProfile', recordId: 'company', ordinal: 1, payload: records[0].payload }]);
  assert(parsed.files['documents/d1_logo.png']);
  assertEquals(parsed.configuration.documents.d1.path, 'x/d1');

  const code = async (data: Uint8Array, company = COMPANY) => {
    try { await parseBackup(data, company); return 'ACCEPTED'; } catch (e: any) { return e.code; }
  };
  assertEquals(await code(bytes, 'z'.repeat(43)), 'RESTORE_WRONG_COMPANY');
  assertEquals(await code(new Uint8Array([1, 2, 3])), 'RESTORE_INVALID_FILE');
  const files = unzipSync(bytes);
  const rezip = (changes: Record<string, Uint8Array>) => zipSync({ ...files, ...changes }) as Uint8Array;
  assertEquals(await code(rezip({ 'records/CompanyProfile.json': strToU8('[]') })), 'RESTORE_CORRUPT');
  assertEquals(await code(rezip({ 'extra.json': strToU8('{}') })), 'RESTORE_CORRUPT');
  const manifest = JSON.parse(strFromU8(files['manifest.json']));
  assertEquals(await code(rezip({ 'manifest.json': strToU8(JSON.stringify({ ...manifest, formatVersion: 2 })) })), 'RESTORE_UNSUPPORTED_VERSION');
  assertEquals(await code(rezip({ 'manifest.json': strToU8(JSON.stringify({ ...manifest, format: 'other' })) })), 'RESTORE_INVALID_FILE');
});
