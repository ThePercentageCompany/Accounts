-- Drive links: an admin can connect Google Drive by pasting the URL of a
-- Google Apps Script web app they deployed, instead of signing in with Google.
-- refresh_token now holds the sealed credential of either kind: the Google
-- refresh token (GOOGLE) or the script's shared secret (SCRIPT).
alter table public.drive_backup_settings
  add column provider text not null default 'GOOGLE' check (provider in ('GOOGLE','SCRIPT')),
  add column script_url text check (script_url is null or (
    length(script_url) <= 600 and
    script_url ~ '^https://script\.google\.com/(a/macros/[A-Za-z0-9.-]+|macros)/s/[A-Za-z0-9_-]+/exec$')),
  add constraint drive_backup_settings_script_url check (provider <> 'SCRIPT' or refresh_token is null or script_url is not null);
comment on column public.drive_backup_settings.refresh_token is
  'AES-GCM sealed credential: Google refresh token (provider GOOGLE) or Apps Script link secret (provider SCRIPT).';
