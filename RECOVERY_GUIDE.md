# Database Recovery Guide

Use this guide when a **database is deleted**, a **table is dropped**, or **data is accidentally erased**.

> **How recovery works:** `restore.sh` **never** drops or overwrites a live database. It always restores into a **brand-new database** named `<database>_restored_<YYYYMMDD_HHMM>` so you can inspect the data safely before touching production.

---

## Quick Reference: Where Your Backups Live

| When was the data still intact? | Backup Tier | Location | Retained For |
|---|---|---|---|
| **Within the last 48 hours** | Hourly | EC2: `backups/snapshots/hourly/` | 48 hours (2 days) |
| **2 to 7 days ago** | Daily | S3: `s3://mano-db-backups/snapshots/daily/` | 7 days (1 week) |
| **7 to 30 days ago** | Weekly (Sunday) | S3: `s3://mano-db-backups/snapshots/weekly/` | 30 days (1 month) |

**Databases backed up:** `MANO_Website_db`, `Attendance_DB`, `MANO-ERP`, `MANO-SHEETS`

---

## Step 1: Connect to EC2 and Stop Further Damage

1. Log in to the EC2 server and go to the backup directory:
   ```bash
   ssh -i <your-key.pem> <user>@<ec2-ip>
   cd /var/www/MANO-DB-Backups
   ```
2. **If the app is actively corrupting or deleting data**, stop the app first:
   ```bash
   pm2 stop <app-name>
   ```
3. **Pause the backup cron job** so a new backup doesn't overwrite `backups/latest/` while you work:
   ```bash
   crontab -e
   ```
   Add `#` at the start of the `backup.sh` line, then save and exit.

---

## Step 2: Find the Snapshot From Before the Data Loss

All snapshot filenames use **India Time (IST)** in the format `mano_db_snapshot_YYYY-MM-DD_HHMM_<tier>.tar.gz`.

- **Loss happened within the last 48 hours (EC2):**
  ```bash
  ls -lh backups/snapshots/hourly/
  ```
- **Loss happened 2 to 7 days ago (S3 daily):**
  ```bash
  ./scripts/s3_download.sh --list daily
  ```
- **Loss happened 7 to 30 days ago (S3 weekly):**
  ```bash
  ./scripts/s3_download.sh --list weekly
  ```

Pick the newest file from **before** the deletion happened.

---

## Step 3: Download the Snapshot (Skip If Using an EC2 Hourly File)

If your chosen snapshot is in S3, download it to EC2:

```bash
./scripts/s3_download.sh <snapshot_filename>
```

Example:
```bash
./scripts/s3_download.sh mano_db_snapshot_2026-12-18_0000_daily.tar.gz
```

This saves the file to `backups/downloads/<snapshot_filename>`.

---

## Step 4: Temporarily Switch to a Restore-Capable MySQL User

The scheduled `db_backup` user is **read-only** and does **not** have permission to create databases.

1. Open `config/backup.conf`:
   ```bash
   nano config/backup.conf
   ```
2. Temporarily set `DB_USER` and `DB_PASS` to a MySQL user that has `CREATE`, `INSERT`, `CREATE ROUTINE`, `TRIGGER`, and `EVENT` privileges (for example, a restore user or admin login).
3. Save and exit. *(You will switch this back to `db_backup` in Step 8.)*

---

## Step 5: Restore Into a New Parallel Database

Choose **one** of the options below:

### Option A: Restore Only One Database (Recommended)

1. Extract the snapshot into a temporary folder:
   ```bash
   mkdir -p /tmp/db_recover
   tar -xzf <path_to_snapshot> -C /tmp/db_recover
   ```
   - For an S3 download: `backups/downloads/<snapshot_filename>`
   - For a local hourly backup: `backups/snapshots/hourly/<snapshot_filename>`

2. Check the extracted `.sql.gz` files:
   ```bash
   ls -lh /tmp/db_recover
   ```

3. Run `restore.sh` for the database you need (example: `Attendance_DB`):
   ```bash
   ./scripts/restore.sh Attendance_DB /tmp/db_recover/Attendance_DB.sql.gz
   ```
   *(Optional: pass `--target <custom_db_name>` to choose the new database name yourself.)*

### Option B: Restore All 4 Databases From the Snapshot

```bash
./scripts/restore.sh <path_to_snapshot>
```

At the end, the script prints the new database name, for example:
```text
Attendance_DB_restored_20261220_1545
```

---

## Step 6: Verify the Restored Data

Connect to MySQL and confirm the missing tables or rows are present in the restored database:

```bash
mysql -u <restore_user> -p -h 127.0.0.1
```

```sql
SHOW DATABASES;
USE Attendance_DB_restored_20261220_1545;
SHOW TABLES;
SELECT COUNT(*) FROM <table_name>;
```

Do not move to Step 7 until you have confirmed the data you need is intact.

---

## Step 7: Recover the Data Into Production

Follow the case that matches your situation:

### Case 1: Only Some Rows or One Table Were Deleted (Live DB Still Exists)
Keep the live database running and copy only the missing data from the restored database into the live database:

- **Restore a single missing table:**
  ```sql
  CREATE TABLE `<live_db>`.`<table_name>` LIKE `<restored_db>`.`<table_name>`;
  INSERT INTO `<live_db>`.`<table_name>`
  SELECT * FROM `<restored_db>`.`<table_name>`;
  ```
- **Restore missing rows into an existing table:**
  ```sql
  INSERT IGNORE INTO `<live_db>`.`<table_name>`
  SELECT * FROM `<restored_db>`.`<table_name>`
  WHERE <condition_for_missing_rows>;
  ```
  *(You can also inspect and export/import the rows visually using DBeaver.)*

### Case 2: The Entire Database Was Deleted
1. Either update the app's `.env` file (`PROD_DB_NAME` / `DB_NAME`) to point to `<db>_restored_<YYYYMMDD_HHMM>`, **or** recreate `<live_db>` and copy tables into it.
2. Start or restart the app:
   ```bash
   pm2 restart <app-name>
   ```
3. Test the live app (login, read/write, and key pages) to confirm everything works.

---

## Step 8: Re-enable Automated Backups

1. Open `config/backup.conf` and change `DB_USER` and `DB_PASS` **back** to `db_backup`.
2. Re-enable the cron job:
   ```bash
   crontab -e
   ```
   Remove the `#` from the `backup.sh` line, then save and exit.
3. Run the health check to confirm backups are healthy:
   ```bash
   ./scripts/verify_backup.sh
   ```

---

## Step 9: Clean Up Temporary Files and Restored DB

Once the team confirms production is healthy:

1. Remove the temporary extract folder on EC2:
   ```bash
   rm -rf /tmp/db_recover
   ```
2. Drop the temporary `*_restored_*` database in MySQL so it does not consume disk space:
   ```sql
   DROP DATABASE `Attendance_DB_restored_20261220_1545`;
   ```
   *(Double-check the `_restored_` suffix before running `DROP DATABASE`.)*

---

## Troubleshooting

| Error | Cause | Fix |
|---|---|---|
| `Access denied` when running `restore.sh` | `config/backup.conf` is still using read-only `db_backup` | Switch `DB_USER`/`DB_PASS` temporarily to a restore-capable user (Step 4) |
| `Database '...' already exists` | Target DB name already exists | Re-run with `--target <new_unique_name>` |
| `Snapshot '...' not found` in S3 | Wrong filename or tier | Run `./scripts/s3_download.sh --list` to check exact filenames |
| `Command 'mysql' not found` | Old script version on EC2 | Run `git pull origin main` in `/var/www/MANO-DB-Backups` |
