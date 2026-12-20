# Database Recovery Guide (Step-by-Step)

Use this guide if a **database is deleted**, a **table is dropped**, or **data is accidentally erased**.

> **Good news:** `restore.sh` never deletes or overwrites a live database. It always creates a **new, separate database** (named `<db>_restored_<date_time>`) so you can safely check the data first.

---

## Before You Start: Where Are the Backups?

| When was the data still there? | Where to look | Kept for |
|---|---|---|
| **Less than 2 days ago (48 hours)** | On EC2: `backups/snapshots/hourly/` | 48 hours |
| **2 to 7 days ago** | In S3: `snapshots/daily/` | 7 days |
| **7 to 30 days ago** | In S3: `snapshots/weekly/` (Sunday backups) | 30 days |

Our 4 backed-up databases are:
- `Attendance_DB`
- `MANO-ERP`
- `MANO-SHEETS`
- `MANO_Website_db`

---

## Step 1: Log In to the EC2 Server

Open your terminal and connect to EC2:

```bash
ssh -i <your-key.pem> <user>@<ec2-ip>
cd /var/www/MANO-DB-Backups
```

---

## Step 2: Pause Automatic Backups (and App Writes)

This stops a new run from overwriting `backups/latest/` while you recover.

1. If the app is actively deleting or corrupting more data, stop it first (for example, `pm2 stop <app-name>`).
2. Pause the hourly backup cron job:
   ```bash
   crontab -e
   ```
   Put a `#` at the start of the `backup.sh` line, then save and exit.

---

## Step 3: Find the Right Backup File

Pick a backup from **before** the data was deleted.

- **If it happened within the last 48 hours (EC2):**
  ```bash
  ls -lh backups/snapshots/hourly/
  ```
  Example filename: `mano_db_snapshot_2026-12-20_1400_hourly.tar.gz`  
  *(Times in filenames are in **India Time / IST**.)*

- **If it happened 2 to 7 days ago (S3 daily):**
  ```bash
  ./scripts/s3_download.sh --list daily
  ```

- **If it happened 7 to 30 days ago (S3 weekly):**
  ```bash
  ./scripts/s3_download.sh --list weekly
  ```

---

## Step 4: Download the Backup (Only If Using S3)

Skip this step if you are using a local hourly file from EC2.

```bash
./scripts/s3_download.sh <exact_filename_from_step_3>
```

Example:
```bash
./scripts/s3_download.sh mano_db_snapshot_2026-12-18_0000_daily.tar.gz
```

The file will be saved to:
```text
backups/downloads/<exact_filename_from_step_3>
```

---

## Step 5: Check You Have a Restore Database User

The normal backup user (`db_backup`) is **read-only**, so it cannot create new databases.

Open `config/backup.conf`:
```bash
nano config/backup.conf
```
Temporarily set `DB_USER` and `DB_PASS` to a MySQL user that can **create databases and insert data** (save and exit).

> **Remember:** You will switch `config/backup.conf` back to `db_backup` in Step 9.

---

## Step 6: Restore Into a New Database

Choose **either** Option A (only one database — fastest) **or** Option B (all 4 databases).

### Option A: Restore Only One Database (Recommended)

1. Unpack the snapshot into a temporary folder:
   ```bash
   mkdir -p /tmp/db_recover
   tar -xzf <path_to_snapshot> -C /tmp/db_recover
   ```
   Example (S3 download):
   ```bash
   tar -xzf backups/downloads/mano_db_snapshot_2026-12-18_0000_daily.tar.gz -C /tmp/db_recover
   ```
   Example (local hourly backup):
   ```bash
   tar -xzf backups/snapshots/hourly/mano_db_snapshot_2026-12-20_1400_hourly.tar.gz -C /tmp/db_recover
   ```

2. Check the unpacked files:
   ```bash
   ls -lh /tmp/db_recover
   ```

3. Restore just the database you need (example: `Attendance_DB`):
   ```bash
   ./scripts/restore.sh Attendance_DB /tmp/db_recover/Attendance_DB.sql.gz
   ```

### Option B: Restore All 4 Databases From the Snapshot

```bash
./scripts/restore.sh <path_to_snapshot>
```
Example:
```bash
./scripts/restore.sh backups/downloads/mano_db_snapshot_2026-12-18_0000_daily.tar.gz
```

At the end, the script prints the **exact name** of the new database, for example:
```text
Attendance_DB_restored_20261220_1430
```

---

## Step 7: Check That Your Data Is Inside

Log into MySQL and verify the new database has your missing data:

```bash
mysql -u <restore_user> -p -h 127.0.0.1
```

Inside MySQL:
```sql
SHOW DATABASES;
USE Attendance_DB_restored_20261220_1430;
SHOW TABLES;
SELECT COUNT(*) FROM <table_name>;
```

Make sure the deleted records are really there before moving on.

---

## Step 8: Put the Data Back

Choose the case that matches what happened:

- **Case 1 — Only some rows or one table were deleted:**
  Copy only the missing table/rows from `<db>_restored_<date_time>` back into your live database (using SQL `INSERT INTO ... SELECT ...` or DBeaver).

- **Case 2 — The whole database was deleted:**
  1. Update the app's `.env` file to use the new database name (`<db>_restored_<date_time>`), **or** rename/move it to the original database name after double-checking with your team.
  2. Start/restart the app (`pm2 restart <app-name>`).
  3. Open the app and test login + normal usage.

---

## Step 9: Turn Backups Back On

1. Open `config/backup.conf` and change `DB_USER` / `DB_PASS` **back** to the read-only `db_backup` user.
2. Re-enable the backup cron job:
   ```bash
   crontab -e
   ```
   Remove the `#` from the start of the `backup.sh` line, then save and exit.
3. Run a quick health check:
   ```bash
   ./scripts/verify_backup.sh
   ```

---

## Step 10: Clean Up (After Everything Is Working)

1. Delete the temporary folder:
   ```bash
   rm -rf /tmp/db_recover
   ```
2. Once the team confirms everything is working properly, drop the temporary restored database in MySQL so it does not waste disk space:
   ```sql
   DROP DATABASE `Attendance_DB_restored_20261220_1430`;
   ```
   *(Double-check the name ends in `_restored_...` before dropping!)*

---

## Quick Troubleshooting

- **`mysql: command not found` or `aws: command not found`:** Make sure you pulled the latest scripts (they set `PATH` automatically).
- **`Database ... already exists`:** `restore.sh` never overwrites an existing database. Run it again with `--target <new_unique_name>`.
- **`Access denied` when restoring:** You are still using the read-only `db_backup` user. See Step 5.
- **Cannot find the file in S3:** Run `./scripts/s3_download.sh --list` to see all available daily and weekly snapshots.
