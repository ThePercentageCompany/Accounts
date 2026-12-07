// deno-lint-ignore-file no-explicit-any
// Called by pg_cron (private.dispatch_drive_backup) every 10 minutes. Claims
// companies whose monthly backup is due and uploads each to Google Drive.
import { createClient } from 'npm:@supabase/supabase-js@2.117.3';
import { beginDriveBackup } from '../_shared/backup.ts';
import { tokenKey } from '../_shared/drive-link.ts';

const bytes = (value: string) => new TextEncoder().encode(value);
const digest = async (s: string) => new Uint8Array(await crypto.subtle.digest('SHA-256', bytes(s)));

async function runDue(db: any) {
  const { data: claimed, error } = await db.rpc('claim_due_drive_backups', { p_limit: 3 });
  if (error) throw Error('BACKUP_QUEUE_UNAVAILABLE');
  const results: any[] = [];
  // Sequential: each backup holds a whole company export in memory.
  for (const job of claimed as any[]) {
    try {
      const run = await beginDriveBackup(db, job.claimed_company, { trigger: 'SCHEDULED', period: job.claimed_period, leased: true });
      await run.finish();
      results.push({ companyId: job.claimed_company, status: 'SUCCEEDED' });
    } catch (e: any) {
      results.push({ companyId: job.claimed_company, status: 'FAILED', code: e?.code ?? 'BACKUP_FAILED' });
    }
  }
  return results;
}

Deno.serve(async request => {
  const secret = Deno.env.get('BACKUP_WORKER_SECRET');
  const expected = await digest(secret ?? ''), actual = await digest(request.headers.get('X-Backup-Worker-Secret') ?? '');
  let difference = 0; for (let i = 0; i < expected.length; i++) difference |= expected[i] ^ actual[i];
  if (request.method !== 'POST' || !secret || difference) return new Response('Unauthorized', { status: 401 });
  if (!tokenKey()) return Response.json({ configured: false }, { status: 503 });
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
  // pg_net gives up after 10 seconds; keep running after replying.
  const work = runDue(db);
  const runtime = (globalThis as any).EdgeRuntime;
  if (runtime?.waitUntil) {
    runtime.waitUntil(work.catch(() => { /* Leases expire and the month retries. */ }));
    return Response.json({ accepted: true }, { status: 202 });
  }
  try { return Response.json({ results: await work }); }
  catch { return Response.json({ code: 'BACKUP_QUEUE_UNAVAILABLE' }, { status: 503 }); }
});
