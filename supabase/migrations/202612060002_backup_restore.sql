-- Restore a company from one of its own backups.
--
-- Restores are staged, previewed, then applied in one transaction that writes
-- business_records exactly like ordinary edits: every changed record gets a
-- new version, so structured projections, record delta sync, Realtime
-- invalidation and task numbers all follow. Records created after the backup
-- are soft-deleted, never purged. A safety backup of the current data is
-- taken first (by the Edge function) so a restore can be undone.

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('company-backups','company-backups',false,null,array['application/zip','application/x-zip-compressed','application/octet-stream'])
on conflict(id) do nothing;

create table public.backup_restores (
  id uuid primary key default gen_random_uuid(),
  company_id text not null references public.companies(id) on delete cascade,
  actor_id uuid references auth.users(id) on delete set null,
  source text not null check (source in ('DRIVE','UPLOAD','SAFETY')),
  source_run uuid references public.drive_backup_runs(id) on delete set null,
  source_restore uuid references public.backup_restores(id) on delete set null,
  status text not null check (status in ('UPLOADING','PREPARING','READY','APPLYING','APPLIED','FAILED','CANCELLED')),
  zip_path text,
  safety_path text,
  backup_created_at timestamptz,
  configuration jsonb,
  preview jsonb,
  summary jsonb,
  error_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  applied_at timestamptz
);
create index backup_restores_company on public.backup_restores(company_id,created_at desc);
alter table public.backup_restores enable row level security;
revoke all on public.backup_restores from public,anon,authenticated;
grant select,insert,update,delete on public.backup_restores to service_role;

create table private.backup_restore_rows (
  restore_id uuid not null references public.backup_restores(id) on delete cascade,
  section text not null check (section ~ '^[A-Za-z]{1,64}$'),
  record_id text not null,
  ordinal bigint not null check (ordinal>0),
  payload jsonb not null check (jsonb_typeof(payload)='object'),
  primary key(restore_id,section,record_id)
);
revoke all on private.backup_restore_rows from public,anon,authenticated;

-- Stages one page (≤1000) of backup records after checking their identity.
create function public.stage_backup_restore_rows(p_restore uuid,p_rows jsonb) returns integer
language plpgsql security definer set search_path='' as $$
declare v_company text;
begin
 select company_id into v_company from public.backup_restores where id=p_restore and status='PREPARING';
 if not found then raise exception 'RESTORE_STATE_CHANGED'; end if;
 if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)>1000 then raise exception 'RESTORE_INVALID_FILE'; end if;
 if exists(select 1 from jsonb_array_elements(p_rows) r where
   jsonb_typeof(r->'payload') is distinct from 'object'
   or coalesce(r->>'section','') !~ '^[A-Za-z]{1,64}$'
   or coalesce(r->>'ordinal','') !~ '^[1-9][0-9]{0,17}$'
   or not (coalesce(r->>'recordId','') ~ '^[A-Za-z0-9_-]{43}$' or (r->>'section'='CompanyProfile' and r->>'recordId'='company'))
   or (r->'payload'->>'companyId') is distinct from v_company
   or (r->'payload'->>'recordId') is distinct from (r->>'recordId')) then
  raise exception 'RESTORE_INVALID_FILE';
 end if;
 insert into private.backup_restore_rows(restore_id,section,record_id,ordinal,payload)
 select p_restore,r->>'section',r->>'recordId',(r->>'ordinal')::bigint,r->'payload' from jsonb_array_elements(p_rows) r;
 return jsonb_array_length(p_rows);
end $$;

create function public.clear_backup_restore_rows(p_restore uuid) returns void
language sql security definer set search_path='' as $$
 delete from private.backup_restore_rows where restore_id=p_restore
$$;

-- One comparison drives both the preview and the apply step.
-- kind: what the admin sees (updated/restored/removed/unchanged);
-- action: what apply does (update/insert/delete/none).
create function private.backup_restore_diff(p_restore uuid)
returns table(section text,record_id text,kind text,action text,ordinal bigint,payload jsonb)
language sql stable security definer set search_path='' as $$
 with r as (select company_id from public.backup_restores where id=p_restore),
 cur as (select b.section,b.record_id,b.payload,b.deleted from public.business_records b join r on b.company_id=r.company_id),
 stg as (select s.section,s.record_id,s.ordinal,s.payload,coalesce((s.payload->>'isDeleted')::boolean,false) as deleted
   from private.backup_restore_rows s where s.restore_id=p_restore),
 pairs as (
  select coalesce(s.section,c.section) as section,coalesce(s.record_id,c.record_id) as record_id,s.ordinal,s.payload,
   s.record_id is not null and not s.deleted as live_backup,c.record_id is not null and not c.deleted as live_now,
   case when s.record_id is not null and c.record_id is not null then
          case when s.payload=c.payload then 'none' else 'update' end
        when s.record_id is not null then case when s.deleted then 'none' else 'insert' end
        else case when c.deleted then 'none' else 'delete' end end as action
  from stg s full join cur c on c.section=s.section and c.record_id=s.record_id
 )
 select section,record_id,
  case when action='none' then 'unchanged' when live_backup and live_now then 'updated'
       when live_backup then 'restored' when live_now then 'removed' else 'unchanged' end,
  action,ordinal,payload
 from pairs
$$;

create function private.backup_restore_counts(p_diff jsonb) returns jsonb
language sql immutable set search_path='' as $$
 with d as (select x->>'section' as section,x->>'kind' as kind from jsonb_array_elements(p_diff) x),
 c as (select section,kind,count(*) as n from d group by section,kind)
 select jsonb_build_object(
  'sections',coalesce((select jsonb_object_agg(section,counts) from
    (select section,jsonb_object_agg(kind,n) as counts from c group by section) s),'{}'::jsonb),
  'totals',coalesce((select jsonb_object_agg(kind,n) from (select kind,sum(n) as n from c group by kind) t),'{}'::jsonb))
$$;

create function public.backup_restore_preview(p_restore uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select private.backup_restore_counts(coalesce(jsonb_agg(jsonb_build_object('section',d.section,'kind',d.kind)),'[]'::jsonb))
 from private.backup_restore_diff(p_restore) d
$$;

-- Side-effect triggers must not treat restored history as new events:
-- no task or salary alerts, and employee access is reconciled once below.
drop trigger zz_task_notification on public.business_records;
create trigger zz_task_notification after insert or update on public.business_records for each row
 when (current_setting('tpc.restoring',true) is distinct from 'on') execute function private.task_assignment_notification();
drop trigger zz_payroll_paid_notification on public.business_records;
create trigger zz_payroll_paid_notification after insert or update on public.business_records for each row
 when (current_setting('tpc.restoring',true) is distinct from 'on') execute function private.notify_payroll_paid();
drop trigger employee_permissions_changed on public.business_records;
create trigger employee_permissions_changed after insert or update on public.business_records for each row
 when (current_setting('tpc.restoring',true) is distinct from 'on') execute function private.employee_permissions_changed();

create function public.apply_backup_restore(p_restore uuid,p_actor uuid,p_configuration jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare v_restore public.backup_restores; v_company public.companies; v_row record; v_ordinal bigint; v_summary jsonb; v_member record;
begin
 select * into v_restore from public.backup_restores where id=p_restore for update;
 if not found or v_restore.status<>'APPLYING' then raise exception 'RESTORE_STATE_CHANGED'; end if;
 if not private.is_admin(v_restore.company_id,p_actor) then raise exception 'ADMIN_REQUIRED'; end if;
 if jsonb_typeof(p_configuration) is distinct from 'object' then raise exception 'RESTORE_INVALID_FILE'; end if;
 -- Same lock order as commit_workspace: the company row first.
 select * into v_company from public.companies where id=v_restore.company_id and deleted_at is null for update;
 if not found then raise exception 'WORKSPACE_CHANGED'; end if;
 perform set_config('tpc.restoring','on',true);

 create temp table restore_diff on commit drop as select * from private.backup_restore_diff(p_restore);
 select private.backup_restore_counts(coalesce(jsonb_agg(jsonb_build_object('section',d.section,'kind',d.kind)),'[]'::jsonb))
   into v_summary from pg_temp.restore_diff d;

 update public.business_records b set version=b.version+1,
   payload=d.payload||jsonb_build_object('recordVersion',b.version+1),
   deleted=coalesce((d.payload->>'isDeleted')::boolean,false),updated_at=now()
 from pg_temp.restore_diff d
 where d.action='update' and b.company_id=v_company.id and b.section=d.section and b.record_id=d.record_id;

 update public.business_records b set version=b.version+1,
   payload=b.payload||jsonb_build_object('isDeleted',true,'recordVersion',b.version+1),deleted=true,updated_at=now()
 from pg_temp.restore_diff d
 where d.action='delete' and b.company_id=v_company.id and b.section=d.section and b.record_id=d.record_id;

 for v_row in select * from pg_temp.restore_diff where action='insert' order by section,ordinal loop
  v_ordinal:=v_row.ordinal;
  if exists(select 1 from public.business_records where company_id=v_company.id and section=v_row.section and ordinal=v_ordinal) then
   select coalesce(max(ordinal),0)+1 into v_ordinal from public.business_records where company_id=v_company.id and section=v_row.section;
  end if;
  insert into public.business_records(company_id,section,record_id,ordinal,version,payload,deleted)
  values(v_company.id,v_row.section,v_row.record_id,v_ordinal,
   greatest(coalesce((v_row.payload->>'recordVersion')::bigint,1),1),
   v_row.payload||jsonb_build_object('recordVersion',greatest(coalesce((v_row.payload->>'recordVersion')::bigint,1),1)),false);
 end loop;

 -- Employee access follows the restored employee records. A restore can
 -- revoke access but never re-activates a revoked membership.
 for v_member in select m.user_id,m.employee_id from public.company_memberships m
   where m.company_id=v_company.id and m.employee_id in
    (select d.record_id from pg_temp.restore_diff d where d.section='Employees' and d.action<>'none') loop
  if exists(select 1 from public.business_records where company_id=v_company.id and section='Employees'
     and record_id=v_member.employee_id and not deleted) then
   perform private.refresh_employee_permissions(v_company.id,v_member.user_id,v_member.employee_id);
  else
   update public.company_memberships set status='REVOKED' where company_id=v_company.id and user_id=v_member.user_id;
   delete from public.section_permissions where company_id=v_company.id and user_id=v_member.user_id;
  end if;
 end loop;

 update public.companies set configuration=p_configuration,revision=revision+1,updated_at=now() where id=v_company.id;
 insert into public.company_changes(company_id,sections,revision)
  values(v_company.id,array(select distinct d.section from pg_temp.restore_diff d where d.action<>'none'),v_company.revision+1);
 insert into private.audit_events(company_id,actor_id,changes)
  values(v_company.id,p_actor,jsonb_build_array(jsonb_build_object('action','restore','restoreId',p_restore,
   'backupCreatedAt',v_restore.backup_created_at,'summary',v_summary)));
 update public.backup_restores set status='APPLIED',summary=v_summary,applied_at=now(),updated_at=now(),configuration=null
  where id=p_restore;
 delete from private.backup_restore_rows where restore_id=p_restore;
 perform set_config('tpc.restoring','off',true);
 return v_summary;
end $$;

revoke all on function public.stage_backup_restore_rows(uuid,jsonb),public.clear_backup_restore_rows(uuid),
 public.backup_restore_preview(uuid),public.apply_backup_restore(uuid,uuid,jsonb),
 private.backup_restore_diff(uuid),private.backup_restore_counts(jsonb) from public,anon,authenticated;
grant execute on function public.stage_backup_restore_rows(uuid,jsonb),public.clear_backup_restore_rows(uuid),
 public.backup_restore_preview(uuid),public.apply_backup_restore(uuid,uuid,jsonb) to service_role;
