-- Monthly company backups to the admin's Google Drive.
-- Tables are service-only: browsers reach them through the admin API, never
-- PostgREST. The Google refresh token is AES-GCM ciphertext produced by the
-- Edge function with BACKUP_TOKEN_KEY; Postgres never sees the plaintext.
create table public.drive_backup_settings (
  company_id text primary key references public.companies(id) on delete cascade,
  enabled boolean not null default false,
  day_of_month smallint not null default 1 check (day_of_month between 1 and 28),
  hour smallint not null default 2 check (hour between 0 and 23),
  retention smallint not null default 12 check (retention between 0 and 120),
  include_documents boolean not null default false,
  google_email text,
  refresh_token text,
  folder_id text,
  connection_status text check (connection_status in ('CONNECTED','RECONNECT_REQUIRED')),
  connected_by uuid references auth.users(id) on delete set null,
  connected_at timestamptz,
  last_success_period text check (last_success_period ~ '^[0-9]{4}-[0-9]{2}$'),
  failed_period text check (failed_period ~ '^[0-9]{4}-[0-9]{2}$'),
  failed_attempts smallint not null default 0,
  lock_until timestamptz,
  updated_at timestamptz not null default now()
);
create table public.drive_backup_runs (
  id uuid primary key default gen_random_uuid(),
  company_id text not null references public.companies(id) on delete cascade,
  trigger text not null check (trigger in ('SCHEDULED','MANUAL')),
  status text not null check (status in ('RUNNING','SUCCEEDED','FAILED')),
  period text check (period ~ '^[0-9]{4}-[0-9]{2}$'),
  actor_id uuid references auth.users(id) on delete set null,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  file_name text,
  drive_file_id text,
  size_bytes bigint,
  record_count integer,
  error_code text
);
create index drive_backup_runs_company on public.drive_backup_runs(company_id,started_at desc);
alter table public.drive_backup_settings enable row level security;
alter table public.drive_backup_runs enable row level security;
revoke all on public.drive_backup_settings,public.drive_backup_runs from public,anon,authenticated;
grant select,insert,update,delete on public.drive_backup_settings,public.drive_backup_runs to service_role;

-- Leases the companies whose monthly backup is due in their own time zone.
-- A month stays due until it succeeds; five failures pause it until next month.
create function public.claim_due_drive_backups(p_limit integer default 3)
returns table(claimed_company text,claimed_period text) language plpgsql security definer set search_path='' as $$
begin
 if p_limit not between 1 and 20 then raise exception 'INVALID_QUERY'; end if;
 return query
 with candidates as (
  select s.company_id,(now() at time zone c.time_zone) as local_now
  from public.drive_backup_settings s join public.companies c on c.id=s.company_id
  where s.enabled and c.deleted_at is null and s.refresh_token is not null and s.connection_status='CONNECTED'
   and (s.lock_until is null or s.lock_until<now())
  for update of s skip locked
 ), due as (
  select company_id,to_char(local_now,'YYYY-MM') as period from candidates x
  join public.drive_backup_settings s using (company_id)
  where (extract(day from local_now)::int>s.day_of_month
     or (extract(day from local_now)::int=s.day_of_month and extract(hour from local_now)::int>=s.hour))
   and s.last_success_period is distinct from to_char(local_now,'YYYY-MM')
   and not (s.failed_period is not distinct from to_char(local_now,'YYYY-MM') and s.failed_attempts>=5)
  order by company_id limit p_limit
 )
 update public.drive_backup_settings s set lock_until=now()+interval '15 minutes'
 from due where s.company_id=due.company_id
 returning s.company_id,due.period;
end $$;
revoke all on function public.claim_due_drive_backups(integer) from public,anon,authenticated;
grant execute on function public.claim_due_drive_backups(integer) to service_role;

-- Complete export pages. Unlike the employee-scoped readers these include
-- deleted rows so a backup is a faithful copy of the company.
create function public.drive_backup_records_page(p_company text,p_section text,p_ordinal bigint,p_limit integer)
returns table(section text,record_id text,ordinal bigint,version bigint,deleted boolean,updated_at timestamptz,payload jsonb)
language sql stable security definer set search_path='' as $$
 select r.section,r.record_id,r.ordinal,r.version,r.deleted,r.updated_at,r.payload from public.business_records r
 where r.company_id=p_company and (r.section,r.ordinal)>(coalesce(p_section,''),coalesce(p_ordinal,0))
 order by r.section,r.ordinal limit least(greatest(p_limit,1),1000)
$$;
create function public.drive_backup_task_page(p_company text,p_table text,p_ordinal bigint,p_limit integer)
returns table(record_id text,ordinal bigint,deleted boolean,payload jsonb)
language plpgsql stable security definer set search_path='' as $$
begin
 if p_table='tasks' then return query select t.record_id,t.ordinal,t.deleted,t.payload from business.tasks t
   where t.company_id=p_company and t.ordinal>p_ordinal order by t.ordinal limit least(greatest(p_limit,1),1000);
 elsif p_table='task_comments' then return query select t.record_id,t.ordinal,t.deleted,t.payload from business.task_comments t
   where t.company_id=p_company and t.ordinal>p_ordinal order by t.ordinal limit least(greatest(p_limit,1),1000);
 elsif p_table='task_activity' then return query select t.record_id,t.ordinal,t.deleted,t.payload from business.task_activity t
   where t.company_id=p_company and t.ordinal>p_ordinal order by t.ordinal limit least(greatest(p_limit,1),1000);
 else raise exception 'INVALID_QUERY'; end if;
end $$;
revoke all on function public.drive_backup_records_page(text,text,bigint,integer),public.drive_backup_task_page(text,text,bigint,integer) from public,anon,authenticated;
grant execute on function public.drive_backup_records_page(text,text,bigint,integer),public.drive_backup_task_page(text,text,bigint,integer) to service_role;

-- Inert until the administrator enables pg_net and sets the Vault secrets
-- tpc_backup_worker_url and tpc_backup_worker_secret.
create function private.dispatch_drive_backup() returns void language plpgsql security definer set search_path='' as $$
declare worker_url text;worker_secret text;
begin
 if not exists(select 1 from public.drive_backup_settings where enabled and connection_status='CONNECTED') then return;end if;
 if to_regclass('vault.decrypted_secrets') is null or to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then return;end if;
 execute 'select decrypted_secret from vault.decrypted_secrets where name=''tpc_backup_worker_url'' limit 1' into worker_url;
 execute 'select decrypted_secret from vault.decrypted_secrets where name=''tpc_backup_worker_secret'' limit 1' into worker_secret;
 if worker_url is null or worker_secret is null then return;end if;
 if worker_url !~ '^https://[a-z0-9]+\.supabase\.co/functions/v1/drive-backup$' then raise exception 'INVALID_WORKER_URL';end if;
 execute 'select net.http_post(url:=$1,body:=''{}''::jsonb,headers:=$2,timeout_milliseconds:=10000)'
 using worker_url,jsonb_build_object('Content-Type','application/json','X-Backup-Worker-Secret',worker_secret);
end $$;
revoke all on function private.dispatch_drive_backup() from public,anon,authenticated;
select cron.schedule('tpc-drive-backup-dispatch','*/10 * * * *','select private.dispatch_drive_backup()');
