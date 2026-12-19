# Mano MySQL Backups (`MANO-DB-Backups`)

Tiered MySQL backups for the Mano databases (`MANO_Website_db`, `Attendance_DB`, `RazorPayments_db`, `MANO-ERP`), run on India time, with a small local footprint on the server and off-site copies in Amazon S3. Restores always go into **new, parallel databases**; the live databases are never dropped or overwritten.

This repository holds only the tooling: scripts, a config template, S3 lifecycle rules and this runbook. It holds no backup data. The cron job, the S3 bucket and its lifecycle rules, the IAM role and MySQL itself are set up on the server and in AWS.

---

## 📑 Table of Contents
1. [How It Works](#-how-it-works)
2. [Retention](#-retention)
3. [Repository Structure](#-repository-structure)
4. [Setup](#-setup)
5. [Schedule (India Time)](#-schedule-india-time)
6. [Restoring Data](#-restoring-data)
7. [Downloading From S3](#-downloading-from-s3)
8. [Diagnostics](#-diagnostics)
9. [Security](#-security)

---

## 🏗️ How It Works

```mermaid
flowchart TD
    A[Cron: every hour] --> B[scripts/backup.sh]
    B --> C{India time?}
    C -->|00:xx on Sunday| W[weekly]
    C -->|00:xx other days| D[daily]
    C -->|any other hour| H[hourly]
    W --> X[mysqldump each DB, gzip, tar.gz snapshot]
    D --> X
    H --> X
    X --> L[Server: backups/snapshots/hourly or daily]
    X --> S[S3: snapshots/hourly, daily, weekly]
    L --> P[Prune: hourly after 48h, daily after 7 days]
    S --> R[S3 lifecycle: hourly 2 days, daily 14 days, weekly 180 days]
```

Each run:
1. Dumps every database with `mysqldump --single-transaction` (consistent, no table locks), including routines, triggers and events. Dumps contain no `DROP DATABASE`, `CREATE DATABASE` or `USE` statements.
2. Packs the dumps into `mano_db_snapshot_<YYYY-MM-DD_HHMM>_<tier>.tar.gz` (time in IST) and copies each dump to `backups/latest/`.
3. Uploads the snapshot to S3. A weekly snapshot is uploaded to both `daily/` and `weekly/`.
4. Deletes expired local snapshots.
5. Exits with an error if any database or upload failed, so cron and monitoring can notice.

Overlapping runs are prevented with a lock: if a backup is still running when the next hour starts, the new run is skipped.

---

## 🗓️ Retention

| Tier | Taken | On the server | In S3 |
|---|---|---|---|
| Hourly | Every hour except midnight | 48 hours | 2 days |
| Daily | Midnight IST | 7 days | 14 days |
| Weekly | Midnight IST on Sunday | Not kept | 180 days |

Server retention is set in `config/backup.conf`. S3 retention is set by the bucket's lifecycle rules in `config/s3-lifecycle.json` (see Setup step 3). To keep weekly snapshots permanently, remove the `mano-db-weekly-180d` rule from that file before applying it.

---

## 📂 Repository Structure

```
MANO-DB-Backups/
├── .gitattributes             # Forces LF line endings so the scripts run on Linux
├── .gitignore                 # Excludes backups, logs and the live backup.conf
├── README.md                  # This runbook
├── backups/                   # Local only (gitignored)
│   ├── latest/                # Newest .sql.gz dump per database
│   ├── snapshots/hourly/      # Kept 48 hours
│   ├── snapshots/daily/       # Kept 7 days
│   └── downloads/             # Snapshots fetched from S3 for a restore (kept 7 days)
├── config/
│   ├── backup.conf.example    # Configuration template (committed)
│   ├── backup.conf            # Live credentials (gitignored, chmod 600)
│   └── s3-lifecycle.json      # S3 retention rules
└── scripts/
    ├── backup.sh              # Tiered backup, S3 upload and local cleanup
    ├── restore.sh             # Restore into new, parallel databases
    ├── s3_download.sh         # List and download snapshots from S3
    └── verify_backup.sh       # System and connectivity diagnostics
```

---

## 🚀 Setup

### 1. Configure credentials
```bash
cp config/backup.conf.example config/backup.conf
chmod 600 config/backup.conf
```
Fill in `DB_USER`, `DB_PASS` and the S3 settings. The MySQL user needs `SELECT`, `SHOW VIEW`, `TRIGGER`, `EVENT` and `LOCK TABLES` for backups, plus `CREATE` and `INSERT` (and the rest of the restored schema's needs) if the same user runs restores.

### 2. Check the system
```bash
./scripts/verify_backup.sh
```

### 3. Apply the S3 retention rules (once)
```bash
aws s3api put-bucket-lifecycle-configuration \
    --bucket mano-db-backups \
    --lifecycle-configuration file://config/s3-lifecycle.json
```
⚠️ This replaces any lifecycle rules the bucket already has. Check first with `aws s3api get-bucket-lifecycle-configuration --bucket mano-db-backups`.

---

## ⏰ Schedule (India Time)

Install one hourly cron job. The script decides the tier from India time, whatever the server's time zone is, but cron must fire on the hour **in IST** so midnight lands at 00:00 IST.

Check the server's time zone with `timedatectl`, then add the matching line with `crontab -e`:

```cron
# Server time zone is Asia/Kolkata:
0 * * * * cd /var/www/MANO-DB-Backups && mkdir -p logs && ./scripts/backup.sh >> logs/cron.log 2>&1

# Server time zone is UTC (EC2 default): IST is UTC+05:30, so run at :30 past each UTC hour
30 * * * * cd /var/www/MANO-DB-Backups && mkdir -p logs && ./scripts/backup.sh >> logs/cron.log 2>&1
```

Manual runs:
```bash
./scripts/backup.sh                 # tier chosen from the current India time
./scripts/backup.sh --tier daily    # force a tier
./scripts/backup.sh --no-s3         # skip the S3 upload
```

---

## 🔄 Restoring Data

`restore.sh` **never drops, overwrites or writes into an existing database**. Every restore creates a new database named `<db>_restored_<YYYYMMDD_HHMM>` (or a name you choose) next to the live one. You can then inspect it, compare it, or copy rows back. Pointing an application at a restored database is a separate, manual step.

```bash
# Every database from the newest local snapshot -> *_restored_<stamp>
./scripts/restore.sh latest

# Every database from a specific snapshot
./scripts/restore.sh backups/snapshots/daily/mano_db_snapshot_2026-12-11_0000_daily.tar.gz

# One database from its newest dump -> MANO-ERP_restored_<stamp>
./scripts/restore.sh MANO-ERP

# One database from a specific dump, into a name you choose (must not exist yet)
./scripts/restore.sh MANO-ERP backups/latest/MANO-ERP.sql.gz --target MANO-ERP_check
```

Restored copies are not cleaned up automatically. Drop them yourself when you no longer need them.

**Full server rebuild:** on a new server, clone this repo, create `config/backup.conf`, download a snapshot from S3 (below) and run `restore.sh` on it. The databases come back as `*_restored_<stamp>`; rename them or point the apps at them as part of the cut-over.

---

## ☁️ Downloading From S3

```bash
./scripts/s3_download.sh --list              # all tiers
./scripts/s3_download.sh --list weekly       # one tier
./scripts/s3_download.sh latest              # newest snapshot of any tier
./scripts/s3_download.sh latest weekly       # newest weekly snapshot
./scripts/s3_download.sh mano_db_snapshot_2026-12-06_0000_weekly.tar.gz
```
Downloads are saved to `backups/downloads/` and removed after 7 days.

---

## 🩺 Diagnostics

```bash
./scripts/verify_backup.sh
```
Checks the required tools, MySQL connectivity and each database, the backup folder, the integrity of the newest local snapshot, and access to the S3 bucket.

---

## 🛡️ Security
- `config/backup.conf` holds credentials and is **gitignored**. Never force-add it, and keep it at `chmod 600`.
- Scripts pass the MySQL password through a private temporary options file, never on the command line.
- Backups are never committed to git. Off-site copies live only in S3.
