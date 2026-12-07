import { assert, owner, other, setup } from './_fixture.ts';

const id = (c: string) => c.repeat(43);
const third = '00000000-0000-0000-0000-000000000003';

Deno.test('restore returns records to the backup through versioned writes without side-effect alerts', async () => {
  const { db, company } = await setup();
  try {
    const q = <T = any>(sql: string, args: unknown[] = []) => db.query<T>(sql, args).then(r => r.rows);
    const put = (section: string, recordId: string, ordinal: number, version: number, payload: Record<string, unknown>) => q(
      `insert into public.business_records(company_id,section,record_id,ordinal,version,payload,deleted) values($1,$2,$3,$4,$5,$6::jsonb,$7)
       on conflict(company_id,section,record_id) do update set version=excluded.version,payload=excluded.payload,deleted=excluded.deleted`,
      [company, section, recordId, ordinal, version,
        JSON.stringify({ companyId: company, recordId, recordVersion: version, isDeleted: false, ...payload }), payload.isDeleted === true]);
    const [c1, c2, e1, e2, t1] = [id('a'), id('b'), id('e'), id('f'), id('t')];
    await q(`insert into auth.users(id,email) values($1,'third@example.test')`, [third]);

    // State at backup time.
    await put('Customers', c1, 2, 1, { name: 'Original' });
    await put('Employees', e1, 2, 1, { fullName: 'Kept', role: 'Staff', employmentStatus: 'ACTIVE', allowedSections: ['Tasks'] });
    await q(`insert into public.company_memberships(company_id,user_id,employee_id,role) values($1,$2,$3,'Staff')`, [company, other, e1]);
    await q('select private.refresh_employee_permissions($1,$2,$3)', [company, other, e1]);
    await put('Tasks', t1, 1, 1, { employeeId: e1, title: 'Task', status: 'TODO', priority: 'MEDIUM', dueDate: '2026-12-31', updatedBy: owner });

    const [{ restore }] = await q<{ restore: string }>(
      `insert into public.backup_restores(company_id,actor_id,source,status) values($1,$2,'UPLOAD','PREPARING') returning id as restore`, [company, owner]);
    const snapshot = await q<{ section: string; recordId: string; ordinal: number; payload: unknown }>(
      `select section,record_id as "recordId",ordinal::int,payload from public.business_records where company_id=$1`, [company]);
    await q('select public.stage_backup_restore_rows($1,$2::jsonb)', [restore, JSON.stringify(snapshot)]);

    // Changes after the backup.
    await put('Customers', c1, 2, 2, { name: 'Changed' });
    await put('Customers', c2, 3, 1, { name: 'Created later' });
    await put('Employees', e2, 3, 1, { fullName: 'Hired later', role: 'Manager', employmentStatus: 'ACTIVE', allowedSections: ['Tasks'] });
    await q(`insert into public.company_memberships(company_id,user_id,employee_id,role) values($1,$2,$3,'Manager')`, [company, third, e2]);
    await q('select private.refresh_employee_permissions($1,$2,$3)', [company, third, e2]);
    await put('Tasks', t1, 1, 2, { employeeId: e2, title: 'Task', status: 'IN_PROGRESS', priority: 'MEDIUM', dueDate: '2026-12-31', updatedBy: owner });

    const [{ preview }] = await q<{ preview: any }>('select public.backup_restore_preview($1) as preview', [restore]);
    assert(preview.sections.Customers.updated === 1 && preview.sections.Customers.removed === 1, JSON.stringify(preview));
    assert(preview.sections.Employees.removed === 1 && preview.sections.Employees.unchanged === 1, JSON.stringify(preview));
    assert(preview.sections.Tasks.updated === 1, JSON.stringify(preview));

    const count = async (sql: string) => Number((await q<{ n: number }>(sql, [company]))[0].n);
    const alerts = await count('select count(*)::int as n from public.notifications where company_id=$1');
    const changes = await count('select count(*)::int as n from private.record_changes where company_id=$1');
    const [{ revision }] = await q<{ revision: number }>('select revision::int from public.companies where id=$1', [company]);

    let early = false;
    try { await q('select public.apply_backup_restore($1,$2,$3::jsonb)', [restore, owner, '{}']); } catch (e) { early = String(e).includes('RESTORE_STATE_CHANGED'); }
    assert(early, 'Apply requires the APPLYING lease.');
    await q(`update public.backup_restores set status='APPLYING' where id=$1`, [restore]);
    let outsider = false;
    try { await q('select public.apply_backup_restore($1,$2,$3::jsonb)', [restore, other, '{}']); } catch (e) { outsider = String(e).includes('ADMIN_REQUIRED'); }
    assert(outsider, 'Only admins can apply.');

    const [{ summary }] = await q<{ summary: any }>(`select public.apply_backup_restore($1,$2,'{"designs":{"x":1}}'::jsonb) as summary`, [restore, owner]);
    assert(summary.totals.updated === 2 && summary.totals.removed === 2, JSON.stringify(summary));

    const row = async (rid: string) => (await q<{ version: number; deleted: boolean; payload: any }>(
      'select version::int,deleted,payload from public.business_records where company_id=$1 and record_id=$2', [company, rid]))[0];
    const restored = await row(c1);
    assert(restored.payload.name === 'Original' && restored.version === 3 && restored.payload.recordVersion === 3, JSON.stringify(restored));
    const removed = await row(c2);
    assert(removed.deleted && removed.payload.isDeleted === true && removed.payload.name === 'Created later' && removed.version === 2);
    const task = (await q<{ employee_id: string; version: number }>('select employee_id,version::int from business.tasks where company_id=$1 and record_id=$2', [company, t1]))[0];
    assert(task.employee_id === e1 && task.version === 3, `Typed task projection follows the restore: ${JSON.stringify(task)}`);

    const members = await q<{ user_id: string; status: string }>('select user_id::text,status from public.company_memberships where company_id=$1', [company]);
    assert(members.find(m => m.user_id === third)?.status === 'REVOKED', 'Employees absent from the backup lose access.');
    assert(members.find(m => m.user_id === other)?.status === 'ACTIVE', 'Restored employees keep access.');
    assert(await count(`select count(*)::int as n from public.section_permissions where company_id=$1 and user_id='${third}'`) === 0);
    assert(await count(`select count(*)::int as n from public.section_permissions where company_id=$1 and user_id='${other}'`) === 1);

    assert(await count('select count(*)::int as n from public.notifications where company_id=$1') === alerts, 'A restore sends no task or salary alerts.');
    assert(await count('select count(*)::int as n from private.record_changes where company_id=$1') === changes + 4, 'Offline clients receive each change.');
    const [company2] = await q<{ revision: number; configuration: any }>('select revision::int,configuration from public.companies where id=$1', [company]);
    assert(company2.revision === revision + 1 && company2.configuration.designs.x === 1);
    assert(await count(`select count(*)::int as n from public.company_changes where company_id=$1 and 'Customers'=any(sections)`) >= 1);
    const [state] = await q<{ status: string }>('select status from public.backup_restores where id=$1', [restore]);
    assert(state.status === 'APPLIED');
    assert(await count('select count(*)::int as n from private.backup_restore_rows r join public.backup_restores b on b.id=r.restore_id where b.company_id=$1') === 0);

    // Ordinary edits still raise alerts once the restore has finished.
    await put('Tasks', t1, 1, 4, { employeeId: e1, title: 'Task', status: 'COMPLETED', priority: 'MEDIUM', dueDate: '2026-12-31', updatedBy: other });
    assert(await count('select count(*)::int as n from public.notifications where company_id=$1') > alerts, 'Triggers resume after the restore.');
  } finally { await db.close(); }
});

Deno.test('restore staging rejects records of another company or with forged identities', async () => {
  const { db, company } = await setup();
  try {
    const [{ restore }] = (await db.query<{ restore: string }>(
      `insert into public.backup_restores(company_id,source,status) values($1,'UPLOAD','PREPARING') returning id as restore`, [company])).rows;
    const good = { section: 'Customers', recordId: id('a'), ordinal: 2, payload: { companyId: company, recordId: id('a') } };
    for (const bad of [
      { ...good, payload: { ...good.payload, companyId: 'x'.repeat(43) } },
      { ...good, payload: { ...good.payload, recordId: id('b') } },
      { ...good, section: 'Bad Section' },
      { ...good, ordinal: 0 },
      { ...good, recordId: 'short', payload: { ...good.payload, recordId: 'short' } },
    ]) {
      let rejected = false;
      try { await db.query('select public.stage_backup_restore_rows($1,$2::jsonb)', [restore, JSON.stringify([bad])]); }
      catch (e) { rejected = String(e).includes('RESTORE_INVALID_FILE'); }
      assert(rejected, JSON.stringify(bad));
    }
    await db.query('select public.stage_backup_restore_rows($1,$2::jsonb)', [restore, JSON.stringify([good])]);
    await db.query(`update public.backup_restores set status='READY' where id=$1`, [restore]);
    let locked = false;
    try { await db.query('select public.stage_backup_restore_rows($1,$2::jsonb)', [restore, JSON.stringify([good])]); }
    catch (e) { locked = String(e).includes('RESTORE_STATE_CHANGED'); }
    assert(locked, 'Only preparing restores accept rows.');
  } finally { await db.close(); }
});
