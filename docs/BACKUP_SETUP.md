# Google Drive Backups & Restore: Setup Guide

This guide sets up automatic monthly backups of every company's data to the admin's Google Drive, and restoring from those backups.

**Time needed:** about 10 minutes with Drive links only, or 20–30 minutes with Google sign-in. Once.
**You need:**
- For Google sign-in only: a Google account that can use Google Cloud Console.
- Owner access to the Supabase project `ifuucosaautgobwsunmp`.
- A computer with Node.js 20+ and this repository checked out.
- Git Bash, on Windows.

---

## What you get

| Feature | Where | Details |
|---|---|---|
| Monthly automatic backup | Settings → Backups | Runs on the day and time you choose, in the company's time zone. A missed month catches up automatically. |
| Back up now | Settings → Backups | Uploads a backup to Drive immediately. |
| Download backup | Settings → Backups | Saves a ZIP of all records to your computer. Works without Google Drive. |
| Keep last N backups | Settings → Backups | Older backups move to the Drive trash, where they can be recovered for 30 days. |
| Restore from a Drive backup | Recent backups → restore icon | Shows exactly what will change before anything happens. |
| Restore from a file | Restore from file… | Restores a backup ZIP from your computer. |
| Undo a restore | Banner in Settings → Backups | Available for 30 days after a restore. |

Each backup is one ZIP file named like `TPC-Backup_Acme-LLC_2027-01-01_0200.zip`. It contains every record, including deleted ones, plus tasks, company settings and user permissions. It can also include uploaded documents. A manifest with SHA-256 checksums lets a restore detect a damaged file.

### Two ways to connect Google Drive

Each company admin chooses one in **Settings → Backups**:

| | **Use a Drive link** | **Sign in with Google** |
|---|---|---|
| Admin does | Pastes a ready-made script into Google Apps Script, deploys it, pastes the link back (about 3 minutes) | Clicks the button and allows access (about 30 seconds) |
| You set up once | Nothing extra (skip Part A) | Google Cloud project, OAuth client, published app (Part A) |
| Works with | Any Google account, including personal Gmail | Any Google account |
| Backup size limit | 30 MB per backup (records only is usually far below this) | No practical limit |
| What TPC can access | Only the backup folder the script creates | Only files TPC created (`drive.file`) |

If you skip Part A, only **Use a Drive link** is shown. If you do Part A, admins see both buttons.

### How it works

```
pg_cron (every 10 min) ──► drive-backup function ──► Google Drive
                               │  (only companies whose day & hour has come)
Admin in app ──► api function ─┤  Connect / Back up now / Restore
                               ▼
                       Supabase Postgres + Storage
```

- The app uses the Google permission **"See, edit, create and delete only the specific Google Drive files you use with this app"** (`drive.file`). It **cannot** see anything else in the Drive.
- The Google sign-in token is stored encrypted (AES-GCM). Browsers can never read it.

---

## Part A: Google Cloud (only for "Sign in with Google", about 15 minutes)

> **Skip this part** if admins will use **Drive links** only. Go straight to Part B and press Enter when the script asks for the Google client ID.

### A1. Create or choose a project
1. Open <https://console.cloud.google.com/>.
2. Click the project picker at the top → **New project**.
3. Name it `TPC Accounts` and click **Create**. Make sure it is selected.

### A2. Turn on the Google Drive API
1. Go to **APIs & Services → Library**.
2. Search for **Google Drive API** and open it.
3. Click **Enable**.

### A3. Set up the consent screen
Google calls this **Google Auth Platform**. In older consoles it is **APIs & Services → OAuth consent screen**.

1. **Branding**
   - App name: `TPC Accounts`.
   - User support email: your email.
   - App home page: `https://accounts.thepercentagecompany.com`.
   - Authorized domains: `thepercentagecompany.com` and `supabase.co`.
   - Developer contact: your email.
   - Click **Save**.
2. **Audience:** choose **External**.
3. **Data Access** → **Add or remove scopes**. Tick these three:
   - `openid`
   - `.../auth/userinfo.email`
   - `.../auth/drive.file`. If it isn't listed, paste `https://www.googleapis.com/auth/drive.file` into "Manually add scopes".

   Click **Update**, then **Save**.
   > `drive.file` is a *non-sensitive* scope, so Google does not require a security review.

### A4. Create the OAuth client
1. Go to **Clients** (older consoles: **Credentials**) → **Create client**.
2. Application type: **Web application**. Name: `TPC Accounts backups`.
3. **Authorized redirect URIs** → **Add URI** and paste exactly:
   ```
   https://ifuucosaautgobwsunmp.supabase.co/functions/v1/api/v1/backup/google/callback
   ```
4. Click **Create**. Copy the **Client ID** (it ends in `.apps.googleusercontent.com`) and the **Client secret**. You need both in Part B.

### A5. Publish the app (important)
1. Go to **Audience** → **Publish app** → **Confirm**.

> ⚠️ While the app is in **Testing** mode, Google expires each sign-in after **7 days**. Backups would then stop with "Google Drive access was removed or expired". Publishing removes this limit.
>
> If you want to test before publishing, add each admin's Google account under **Audience → Test users**.

---

## Part B: Supabase (about 5 minutes)

### Option 1: Setup script (recommended)

From the repository root, in Git Bash or a terminal:

```bash
npx supabase login                 # once, opens the browser
bash scripts/setup-backups.sh
```

The script asks for the Client ID and secret (press **Enter** to skip them and use Drive links only), then:

1. Checks you are logged in and linked to `ifuucosaautgobwsunmp`.
2. Saves the Edge Function secrets. It generates the two random keys for you, and keeps an existing `BACKUP_TOKEN_KEY` instead of replacing it.
3. Shows the pending database migrations, then applies them after you confirm.
4. Deploys the `api` and `drive-backup` functions.
5. Writes `supabase/.temp/backup-vault.sql`, which sets up the monthly scheduler.

Then finish the scheduler:

6. Open the Supabase SQL Editor: <https://supabase.com/dashboard/project/ifuucosaautgobwsunmp/sql/new>
7. Paste the contents of `supabase/.temp/backup-vault.sql` and click **Run**. The last result should show one row: `tpc-drive-backup-dispatch | */10 * * * * | true`.
8. **Delete** `supabase/.temp/backup-vault.sql`, because it contains a secret.

Tip: run `DRY_RUN=1 bash scripts/setup-backups.sh` first to see every step without changing anything.

### Option 2: Manual setup

| Step | Command / place |
|---|---|
| Secrets | Dashboard → Edge Functions → Secrets. Add `BACKUP_TOKEN_KEY` and `BACKUP_WORKER_SECRET`, random values of 32+ characters each. For Google sign-in, also add `GOOGLE_OAUTH_CLIENT_ID` and `GOOGLE_OAUTH_CLIENT_SECRET`. |
| Migrations | `npx supabase db push --remote=ifuucosaautgobwsunmp --dry-run`, then the same without `--dry-run` (older CLIs: `--linked`) |
| Functions | `npx supabase functions deploy api drive-backup --project-ref ifuucosaautgobwsunmp` |
| Scheduler | SQL Editor: `create extension if not exists pg_net with schema extensions;` then create Vault secrets `tpc_backup_worker_url` = `https://ifuucosaautgobwsunmp.supabase.co/functions/v1/drive-backup` and `tpc_backup_worker_secret` = the same value as `BACKUP_WORKER_SECRET`. |

> ⚠️ **Never change `BACKUP_TOKEN_KEY` after setup.** It encrypts the stored Google tokens and Drive link keys. Changing it disconnects every company, and each admin then has to reconnect Google Drive.

The web app needs no rebuild for the backend. Deploy the latest web build as usual (Vercel) so admins get the new **Backups** section and the `drive-connected.html` page.

---

## Part C: Turn on backups (each company admin, 1–3 minutes)

Sign in as the company **admin** → **Settings** → **Backups**, then connect in one of two ways.

### C1. Use a Drive link (no Google sign-in)

1. Click **Use a Drive link**. A window shows 4 steps and the backup script for this company.
2. Click **Copy script**. The script contains a private key for this company, so don't share it.
3. Click **Open Apps Script**. This opens a new project at script.google.com. Make sure you are signed in to the Google account that should keep the backups.
4. Delete the sample code, paste the script, and press **Ctrl+S** to save. You can name the project, for example "TPC Backups".
5. Click **Deploy → New deployment**. Click the gear icon next to "Select type" and choose **Web app**. Set:
   - **Execute as:** Me
   - **Who has access:** Anyone
6. Click **Deploy**, then **Authorize access** and choose your account. If Google says **"Google hasn't verified this app"**, click **Advanced → Go to TPC Backups (unsafe)**. This is your own script, so it is safe. Then click **Allow**.
7. Copy the **Web app URL**, which ends in `/exec`, paste it into the TPC window and click **Connect**.
8. TPC checks the link. The Backups card then shows your account "· via Drive link" and **Active**.

"Who has access: Anyone" only means TPC's server can call the link. Every request must carry the private key from the script, and the script only touches its own backup folder.

### C2. Sign in with Google (if Part A is done)

1. Click **Sign in with Google**. A Google tab opens.
2. Choose the Google account. **Tick the Google Drive box** on the permission screen and click **Continue**.
3. The tab shows **"Google Drive connected"**. Close it. The Backups card now shows the account and **Active**.

### Then, for either way

1. Check the schedule: **Day of month**, **Time**, **Keep in Drive**, and **Include uploaded documents**. If you change anything, click **Save schedule**.
2. Click **Back up to Drive now**. Within a minute or two **Recent backups** shows a green tick.
3. Click **Open folder** and confirm the ZIP is in `TPC Accounts Backups - <company>`.

Monthly backups switch on automatically the first time you connect.

---

## Part D: Practise a restore (recommended, 5 minutes)

Do this once so you know the process before you ever need it. Use a test company if you have one. On a live company, the restore can be undone.

1. Click **Back up to Drive now** and wait for the green tick.
2. Make a small change, for example rename a customer.
3. In **Recent backups**, click the **restore icon** (↺) on the backup from step 1.
4. The app downloads and verifies the backup, then shows **What will change**, for example "1 changed".
5. Type the company name to confirm, then click **Restore company**.
6. The customer has its old name again. A banner says **Restored to the backup from …** with **Undo restore**.
7. Click **Undo restore** and confirm. The customer's new name is back.

### What a restore does
- Every record returns to exactly how it was in the backup. Edits made since then are undone.
- Records created after the backup are **removed**. They are kept in history as deleted, never erased.
- Records deleted since the backup are **brought back**.
- Company settings and document designs return to the backup's version. Uploaded documents that were deleted since are re-uploaded if the backup includes them.
- **Employee access:** employees not in the backup lose app access. A restore **never re-activates** revoked access. Re-issue access in Employees if needed.
- No task or salary notifications are sent for restored records.
- Other users' apps pick up the restored data automatically as they sync.
- A **safety copy** of the data from just before the restore is saved, so **Undo restore** works for 30 days.
- You must confirm within **1 hour** of the preview. The restore is all-or-nothing: if anything fails, nothing changes.

### Restore options
| Situation | What to do |
|---|---|
| Undo mistakes made in the last month(s) | Restore the Drive backup from before the mistake. |
| You have a ZIP on your computer | **Restore from file…** and pick the `.zip`. |
| A restore was wrong | **Undo restore**, within 30 days. |
| Google Drive was disconnected | Reconnect first. Drive backups are restored with the connected account. |

A backup can only be restored into **the same company** it came from. The app refuses other companies' backups.

---

## Part E: How scheduling works

- The scheduler checks every 10 minutes. A company is backed up once its chosen **day and hour** have arrived **in its own time zone**, once per month.
- If the server was down or the backup failed, it retries every 10 minutes, up to 5 times that month. Failures show in red under **Recent backups**, and the badge shows **Needs attention**.
- Days are limited to 1–28 so every month has the day.
- **Keep in Drive** moves older backups to the Drive trash. Choose **All backups** to keep everything.

---

## Troubleshooting

| Message or symptom | Cause | Fix |
|---|---|---|
| "Google Drive backups need a one-time server setup" | Secrets missing or `BACKUP_TOKEN_KEY` shorter than 32 characters | Part B, then redeploy `api`. |
| Google shows **"redirect_uri_mismatch"** | Redirect URI not on the OAuth client | Part A4, step 3. Paste it exactly, with no trailing slash. |
| Google shows **"Access blocked: app has not completed verification"** | App is in Testing mode and the account isn't a test user | Publish (A5) or add the account as a test user. |
| "Google Drive access was not allowed" | The Drive box wasn't ticked | Connect again and tick the Google Drive permission. |
| "Google Drive access was removed or expired" | Access removed in Google, password changed, or the 7-day Testing limit | Click **Reconnect**. If it keeps happening weekly, publish the app (A5). |
| "That is not a Google Apps Script web app link" | The pasted link is the editor URL or a "/dev" test link | In Apps Script, use **Deploy → Manage deployments** and copy the **Web app URL** ending in `/exec`. |
| "The Drive link asks Google to sign in" | The deployment's **Who has access** is not **Anyone** | **Deploy → Manage deployments → Edit (pencil)**, set **Anyone**, **Deploy**, and paste the link again. |
| "The link answered, but not with the TPC Accounts script" | Old or edited code, a missing deploy, or the script of another company | Click **Copy script** again, replace all code in the project, save, then **Deploy → New deployment** and paste the new link. |
| "The Drive link stopped working" | The Apps Script project or deployment was deleted, or the script was changed | Click **Reconnect** and repeat C1. The backups already in Drive are kept. |
| "This backup is larger than a Drive link can carry (30 MB)" | Uploaded documents make the backup too big for Apps Script | Turn off **Include uploaded documents**, or use **Sign in with Google** instead. |
| "The Google Drive API is turned off in your Google Cloud project" | Step A2 was skipped, or done in a different project from the OAuth client | Open <https://console.cloud.google.com/apis/library/drive.googleapis.com>, check the project picker at the top shows the project of your OAuth client, click **Enable**, wait 2 minutes, then **Back up to Drive now**. |
| "Google Drive rejected the upload" | Any other refusal from Google | Open Supabase → Edge Functions → `api` (or `drive-backup`) → Logs and search for "Google Drive refused". The line shows Google's exact reason. |
| "Google Drive is full" | No Drive storage left | Free up space, or lower **Keep in Drive**. |
| Monthly backup never runs, but "Back up now" works | Scheduler not set up | Part B steps 6–7. Check that `select * from cron.job where jobname='tpc-drive-backup-dispatch'` returns a row, and that the Vault secret matches `BACKUP_WORKER_SECRET`. |
| "The backup stopped before finishing" | Very large company or a timeout | Turn off **Include uploaded documents**, or upgrade the Supabase plan for longer function time. |
| "This file is not a TPC Accounts backup" | Wrong file, or the ZIP was re-packed | Use the original ZIP from Drive or the Download button. |
| "The backup file is damaged (checksum mismatch)" | The file was edited or corrupted | Use another backup. |
| "This backup belongs to a different company" | Wrong company is open | Open the company the backup came from. |
| "This backup file is larger than the storage upload limit" | Storage upload limit (Free plan: 50 MB per file) | Restore it from Drive instead, or raise the limit in Storage settings. |
| "The backup could not be applied to the current data. Nothing was changed." | The data no longer fits the current database rules | Contact the developer with the time of the attempt (Edge Function logs). |

Logs: Supabase Dashboard → Edge Functions → `drive-backup` / `api` → Logs.

---

## Security notes

- Only company **admins** can connect Drive, change the schedule, download a backup, or restore.
- With Google sign-in, the app's Google access is limited to files it creates (`drive.file`).
- With a Drive link, the script runs as the admin but only creates, lists, trashes and reads files in its own backup folder. Requests without the company's private key are refused.
- The Google token and the Drive link key are encrypted with `BACKUP_TOKEN_KEY` and are never sent back to browsers.
- The connect link is signed and expires after 10 minutes. It is bound to one admin and one company.
- Backup ZIPs contain all company data, including salaries. Keep the Drive folder private and don't share downloaded ZIPs.
- **Disconnect** stops backups and revokes the app's Google access. For a Drive link, also delete the Apps Script project to remove it completely. Backups already in Drive are kept.

---

## Reference: backup file format (version 1)

```
manifest.json            format, companyId, createdAt, counts, SHA-256 of every file
company.json             company row (settings, designs, documents list), memberships, permissions
records/<Section>.json   every record: recordId, ordinal, version, deleted, updatedAt, payload
tasks/*.json             typed task tables (informational; tasks are restored from records/Tasks.json)
documents/<id>_<name>    uploaded files (only if "Include uploaded documents" is on)
```

---

## Setup checklist

- [ ] (Google sign-in only) A2 Google Drive API enabled
- [ ] (Google sign-in only) A3 Consent screen with `openid`, `email`, `drive.file`
- [ ] (Google sign-in only) A4 Web OAuth client with the exact redirect URI
- [ ] (Google sign-in only) A5 App published (or admins added as test users)
- [ ] B Secrets saved, migrations applied, `api` + `drive-backup` deployed
- [ ] B Vault SQL run, the cron job row is visible, and the SQL file is deleted
- [ ] Latest web app deployed
- [ ] C Each company admin connected Drive (link or sign-in) and saw a green backup
- [ ] D Practised a restore and an undo once
