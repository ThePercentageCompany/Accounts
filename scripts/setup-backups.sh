#!/usr/bin/env bash
# Sets up Google Drive backups on the Supabase project (Part B of
# docs/BACKUP_SETUP.md). Run from the repository root. The Google OAuth client
# (Part A) is optional: without it, admins connect Drive with a Drive link.
#
#   bash scripts/setup-backups.sh
#
# Environment overrides: PROJECT_REF, GOOGLE_OAUTH_CLIENT_ID,
# GOOGLE_OAUTH_CLIENT_SECRET, SKIP_GOOGLE=1 (Drive links only, no sign-in),
# YES=1 (no prompts), DRY_RUN=1 (print only),
# ROTATE_TOKEN_KEY=1 (replace BACKUP_TOKEN_KEY; disconnects every company).
set -euo pipefail

PROJECT_REF="${PROJECT_REF:-ifuucosaautgobwsunmp}"
SUPABASE_URL="https://${PROJECT_REF}.supabase.co"
WORKER_URL="${SUPABASE_URL}/functions/v1/drive-backup"
REDIRECT_URI="${SUPABASE_URL}/functions/v1/api/v1/backup/google/callback"
VAULT_SQL="supabase/.temp/backup-vault.sql"

bold() { printf '\n\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
fail() { printf '\n\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }
confirm() {
  [[ "${YES:-}" == 1 || "${DRY_RUN:-}" == 1 ]] && return 0
  read -r -p "  $1 [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}
run() {
  if [[ "${DRY_RUN:-}" == 1 ]]; then printf '  [dry run] %s\n' "$*"; else "$@"; fi
}
random_secret() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -base64 48 | tr -d '\n/+=' | cut -c1-48
  else node -e "process.stdout.write(require('crypto').randomBytes(36).toString('base64url'))"; fi
}

[[ -f supabase/config.toml && -d supabase/functions/drive-backup ]] || fail "Run this from the repository root."
command -v npx >/dev/null 2>&1 || fail "Node.js (npx) is required."

bold "Step 1/6 · Check the Supabase CLI login and project"
info "Project: ${PROJECT_REF}"
if [[ "${DRY_RUN:-}" != 1 ]]; then
  npx -y supabase projects list >/dev/null 2>&1 || fail "Run 'npx supabase login' first."
  linked="$(cat supabase/.temp/project-ref 2>/dev/null || true)"
  if [[ "$linked" != "$PROJECT_REF" ]]; then
    info "This folder is linked to '${linked:-nothing}'."
    confirm "Link it to ${PROJECT_REF} now?" || fail "Link the project, then run again."
    npx -y supabase link --project-ref "$PROJECT_REF"
  fi
fi
info "OK"

bold "Step 2/6 · Google OAuth client (optional)"
info "Needed only for the 'Sign in with Google' button. Without it, admins"
info "connect with 'Use a Drive link' (no Google Cloud project needed)."
client_id="${GOOGLE_OAUTH_CLIENT_ID:-}"
client_secret="${GOOGLE_OAUTH_CLIENT_SECRET:-}"
if [[ "${SKIP_GOOGLE:-}" != 1 && -z "$client_id" ]]; then
  info "Authorized redirect URI that must be on the OAuth client:"
  info "  ${REDIRECT_URI}"
  if [[ "${YES:-}" != 1 ]]; then read -r -p "  Google OAuth client ID (press Enter to skip): " client_id; fi
fi
if [[ -n "$client_id" ]]; then
  [[ -n "$client_secret" ]] || { read -r -s -p "  Google OAuth client secret (hidden): " client_secret; echo; }
  [[ "$client_id" == *.apps.googleusercontent.com ]] || fail "The client ID should end with .apps.googleusercontent.com"
  [[ ${#client_secret} -ge 10 ]] || fail "The client secret looks too short."
else
  info "Skipped. Admins will use Drive links. Run again later to add Google sign-in."
fi

bold "Step 3/6 · Edge Function secrets"
existing=""
[[ "${DRY_RUN:-}" == 1 ]] || existing="$(npx -y supabase secrets list --project-ref "$PROJECT_REF" 2>/dev/null || true)"
env_file="$(mktemp)"; chmod 600 "$env_file"; trap 'rm -f "$env_file"' EXIT
if [[ -n "$client_id" ]]; then
  {
    echo "GOOGLE_OAUTH_CLIENT_ID=${client_id}"
    echo "GOOGLE_OAUTH_CLIENT_SECRET=${client_secret}"
  } >"$env_file"
fi
if grep -q "BACKUP_TOKEN_KEY" <<<"$existing" && [[ "${ROTATE_TOKEN_KEY:-}" != 1 ]]; then
  info "BACKUP_TOKEN_KEY already exists. Keeping it (changing it would disconnect every company's Drive)."
else
  [[ "${ROTATE_TOKEN_KEY:-}" == 1 ]] && { info "ROTATE_TOKEN_KEY=1: every company will need to reconnect Google Drive."; confirm "Rotate the key?" || fail "Stopped."; }
  echo "BACKUP_TOKEN_KEY=$(random_secret)" >>"$env_file"
  info "Generated BACKUP_TOKEN_KEY."
fi
# The worker secret is replaced together with its Vault copy in step 6.
worker_secret="$(random_secret)"
echo "BACKUP_WORKER_SECRET=${worker_secret}" >>"$env_file"
info "Generated BACKUP_WORKER_SECRET."
confirm "Save these secrets to ${PROJECT_REF}?" || fail "Stopped before changing anything."
run npx -y supabase secrets set --project-ref "$PROJECT_REF" --env-file "$env_file"

bold "Step 4/6 · Database migrations"
# Newer CLIs push to a local Docker database unless told otherwise; target the
# online project explicitly (older CLIs use --linked).
if npx -y supabase db push --help 2>/dev/null | grep -q -- '--remote'; then db_target=(--remote="$PROJECT_REF")
else db_target=(--linked); fi
info "Preview of pending migrations on ${PROJECT_REF}:"
run npx -y supabase db push "${db_target[@]}" --dry-run
confirm "Apply these migrations to ${PROJECT_REF}?" || fail "Stopped. Secrets are saved; run again to continue."
run npx -y supabase db push "${db_target[@]}"

bold "Step 5/6 · Deploy Edge Functions"
confirm "Deploy 'api' and 'drive-backup' to ${PROJECT_REF}?" || fail "Stopped."
run npx -y supabase functions deploy api drive-backup --project-ref "$PROJECT_REF"

bold "Step 6/6 · Monthly scheduler (pg_net + Vault)"
mkdir -p "$(dirname "$VAULT_SQL")"
umask 077
cat >"$VAULT_SQL" <<SQL
-- TPC Accounts: Google Drive backup scheduler. Paste into Supabase Dashboard
-- → SQL Editor → Run. Then delete this file (it contains a secret).
create extension if not exists pg_net with schema extensions;
do \$\$
declare v uuid;
begin
  select id into v from vault.secrets where name = 'tpc_backup_worker_url';
  if v is null then perform vault.create_secret('${WORKER_URL}', 'tpc_backup_worker_url');
  else perform vault.update_secret(v, '${WORKER_URL}'); end if;
  select id into v from vault.secrets where name = 'tpc_backup_worker_secret';
  if v is null then perform vault.create_secret('${worker_secret}', 'tpc_backup_worker_secret');
  else perform vault.update_secret(v, '${worker_secret}'); end if;
end \$\$;
-- Expect one row: tpc-drive-backup-dispatch, */10 * * * *
select jobname, schedule, active from cron.job where jobname = 'tpc-drive-backup-dispatch';
SQL
info "Wrote ${VAULT_SQL} (private, git-ignored)."
info "Open https://supabase.com/dashboard/project/${PROJECT_REF}/sql/new,"
info "paste that file's contents, select Run, then delete the file."
info "The worker secret above must match BACKUP_WORKER_SECRET, so run the SQL now."

bold "Done. Verify in the app:"
info "1. Sign in as a company admin → Settings → Backups."
info "2. Select 'Use a Drive link' and follow the 4 steps (or 'Sign in with Google')."
info "3. Select 'Back up to Drive now' and wait for the green tick in Recent backups."
info "4. Open the folder in Drive and check the ZIP is there."
info "Full guide and troubleshooting: docs/BACKUP_SETUP.md"
