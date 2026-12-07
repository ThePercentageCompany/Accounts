import { assert, owner, other, setup } from './_fixture.ts';

Deno.test('monthly backups are claimed once per month in the company time zone', async () => {
  const { db, company } = await setup();
  try {
    await db.query(`update public.companies set time_zone='Pacific/Kiritimati' where id=$1`, [company]);
    const local = (await db.query<{ day: number; period: string }>(
      `select extract(day from now() at time zone 'Pacific/Kiritimati')::int as day,to_char(now() at time zone 'Pacific/Kiritimati','YYYY-MM') as period`)).rows[0];
    await db.query(`insert into public.drive_backup_settings(company_id,enabled,day_of_month,hour,refresh_token,connection_status)
      values($1,true,$2,0,'v1.sealed.token','CONNECTED')`, [company, Math.min(local.day, 28)]);
    const claim = async () => (await db.query<{ claimed_company: string; claimed_period: string }>(
      'select * from public.claim_due_drive_backups(3)')).rows;

    const first = await claim();
    assert(first.length === 1 && first[0].claimed_company === company && first[0].claimed_period === local.period, JSON.stringify(first));
    assert((await claim()).length === 0, 'A leased company must not be claimed twice.');

    await db.query(`update public.drive_backup_settings set lock_until=null,last_success_period=$2 where company_id=$1`, [company, local.period]);
    assert((await claim()).length === 0, 'A month that succeeded must not run again.');

    await db.query(`update public.drive_backup_settings set last_success_period=null,failed_period=$2,failed_attempts=5 where company_id=$1`, [company, local.period]);
    assert((await claim()).length === 0, 'Five failures pause the month.');

    await db.query(`update public.drive_backup_settings set failed_attempts=1 where company_id=$1`, [company]);
    assert((await claim()).length === 1, 'Fewer failures retry.');

    await db.query(`update public.drive_backup_settings set lock_until=null,connection_status='RECONNECT_REQUIRED' where company_id=$1`, [company]);
    assert((await claim()).length === 0, 'Revoked access waits for reconnection.');

    if (local.day < 28) {
      await db.query(`update public.drive_backup_settings set connection_status='CONNECTED',failed_period=null,day_of_month=28 where company_id=$1`, [company]);
      assert((await claim()).length === 0, 'Backups wait for the scheduled day.');
    }

    let invalid = false;
    try { await db.query('select * from public.claim_due_drive_backups(50)'); } catch { invalid = true; }
    assert(invalid);
  } finally { await db.close(); }
});

Deno.test('backup export pages cover every section including deleted records and settings cascade with the company', async () => {
  const { db, company } = await setup();
  try {
    for (let i = 1; i <= 3; i++) {
      const id = `k${i}`.padEnd(43, 'x');
      await db.query(`insert into public.business_records(company_id,section,record_id,ordinal,version,payload,deleted)
        values($1,'Customers',$2,$3,1,jsonb_build_object('recordId',$2::text,'companyId',$1::text,'name','Customer'),$4)`, [company, id, i + 1, i === 3]);
    }
    const page = async (section: string, ordinal: number, limit: number) => (await db.query<{ section: string; ordinal: number; deleted: boolean }>(
      'select * from public.drive_backup_records_page($1,$2,$3,$4)', [company, section, ordinal, limit])).rows;
    const all: { section: string; ordinal: number; deleted: boolean }[] = [];
    for (let cursor = { section: '', ordinal: 0 }; ;) {
      const rows = await page(cursor.section, cursor.ordinal, 2);
      all.push(...rows);
      if (rows.length < 2) break;
      cursor = { section: rows[1].section, ordinal: Number(rows[1].ordinal) };
    }
    const customers = all.filter(r => r.section === 'Customers');
    assert(customers.length === 3 && customers.some(r => r.deleted), JSON.stringify(all));
    assert(new Set(all.map(r => `${r.section}:${r.ordinal}`)).size === all.length, 'Pages must not repeat rows.');

    await db.exec('set role authenticated');
    let denied = false;
    try { await db.query('select * from public.drive_backup_settings'); } catch { denied = true; }
    assert(denied, 'Browsers must not read backup tokens.');
    await db.exec('reset role');

    await db.query(`insert into public.drive_backup_settings(company_id,refresh_token,connection_status) values($1,'v1.a.b','CONNECTED')`, [company]);
    await db.query(`insert into public.drive_backup_runs(company_id,trigger,status) values($1,'MANUAL','SUCCEEDED')`, [company]);
    await db.query('select public.begin_workspace_deletion($1,$2)', [company, owner]);
    await db.query('select public.complete_workspace_deletion($1,$2)', [company, owner]);
    assert((await db.query('select 1 from public.drive_backup_settings union all select 1 from public.drive_backup_runs')).rows.length === 0);
    void other;
  } finally { await db.close(); }
});

Deno.test('Drive link connections are stored with a validated script URL and claimed like sign-in ones', async () => {
  const { db, company } = await setup();
  try {
    const rejects = async (sql: string, args: unknown[]) => { try { await db.query(sql, args); return false; } catch { return true; } };
    assert(await rejects(`insert into public.drive_backup_settings(company_id,provider,refresh_token,connection_status) values($1,'SCRIPT','v1.a.b','CONNECTED')`, [company]),
      'A link connection needs its script URL.');
    assert(await rejects(`insert into public.drive_backup_settings(company_id,provider,script_url) values($1,'SCRIPT','https://evil.example/macros/s/abc/exec')`, [company]),
      'Only Google Apps Script URLs are stored.');
    await db.query(`insert into public.drive_backup_settings(company_id,enabled,day_of_month,hour,provider,script_url,refresh_token,connection_status)
      values($1,true,1,0,'SCRIPT','https://script.google.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec','v1.sealed.secret','CONNECTED')`, [company]);
    await db.query(`update public.companies set time_zone='UTC' where id=$1`, [company]);
    const claimed = (await db.query('select * from public.claim_due_drive_backups(3)')).rows;
    assert(claimed.length === 1, 'Link connections take part in the monthly schedule.');
  } finally { await db.close(); }
});
