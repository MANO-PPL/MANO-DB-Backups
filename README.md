# Mano MySQL Backup, Git Sync & Disaster Recovery System (`mano-db-backups`)

Automated daily multi-database backups for the Mano ecosystem with **in-repository snapshot storage**, **automated GitHub synchronization**, **Amazon S3 off-site sync**, a **7-day rolling retention policy**, and **1-command total disaster recovery**.

---

## 📑 Table of Contents
1. [Architecture Overview](#-architecture-overview)
2. [Repository Structure](#-repository-structure)
3. [Quick Start & Initial Setup](#-quick-start--initial-setup)
4. [Automated Daily Backup & GitHub Sync](#-automated-daily-backup--github-sync)
5. [Disaster Recovery Runbook](#-disaster-recovery-runbook)
6. [Amazon S3 Off-site Backup](#-amazon-s3-off-site-backup)
7. [Diagnostics & Health Check](#-diagnostics--health-check)

---

## 🏗️ Architecture Overview

```mermaid
flowchart TD
    subgraph Daily Automated Flow [Every Night @ 00:00 Midnight]
        A[Cron Job: 0 0 * * *] --> B[scripts/backup.sh]
        B --> C[mysqldump with --single-transaction --routines --triggers --databases]
        C --> D[Dumps: MANO_Website_db, Attendance_DB, RazorPayments_db, MANO-ERP]
        D --> E[Package into backups/snapshots/mano_db_snapshot_YYYY-MM-DD.tar.gz]
        E --> F[Prune backups older than 7 days]
        E --> G[git commit & git push to GitHub origin/main]
        E --> H[aws s3 cp to s3://mano-db-backups/daily/]
    end

    subgraph Disaster Recovery [Corrupted / Clean EC2 Instance]
        I[New EC2 / Local Server] --> J[git clone <repo_url>]
        J --> K[./scripts/restore.sh latest --force]
        K --> L[All 4 Databases, Schemas & Tables Fully Restored]
        L --> M[Website, Attendance & ERP Back Online]
    end
```

---

## 📂 Repository Structure

```
mano-db-backups/
├── .gitignore                 # Excludes raw .sql, logs, and live backup.conf
├── README.md                  # Operational runbook
├── backups/                   # Tracked in Git
│   ├── .gitkeep
│   ├── latest/                # Latest individual .sql.gz dumps per database
│   │   ├── MANO_Website_db.sql.gz
│   │   ├── Attendance_DB.sql.gz
│   │   ├── RazorPayments_db.sql.gz
│   │   └── MANO-ERP.sql.gz
│   └── snapshots/             # Daily full-archive snapshots (.tar.gz)
│       └── mano_db_snapshot_YYYY-MM-DD_HHMMSS.tar.gz
├── config/
│   ├── backup.conf.example    # Configuration template (committed)
│   └── backup.conf            # Live credentials (gitignored, chmod 600)
└── scripts/
    ├── backup.sh              # Main automated backup, retention, git push & S3 sync
    ├── restore.sh             # 1-command total or single-DB restore script
    ├── s3_download.sh         # Helper to download snapshots from Amazon S3
    └── verify_backup.sh       # System & connectivity diagnostics
```

---

## 🚀 Quick Start & Initial Setup

### 1. Configure Credentials & Paths
Copy the configuration template to `config/backup.conf` and set read/write permissions for the current user only:

```bash
cp config/backup.conf.example config/backup.conf
chmod 600 config/backup.conf
```

Edit `config/backup.conf` with your actual MySQL database credentials and settings:
```bash
DB_USER="dev_admin"
DB_PASS="6K33G24zPJean5Y"
DB_HOST="127.0.0.1"
DB_PORT="3306"

# List of databases to backup
DATABASES=(
    "MANO_Website_db"
    "Attendance_DB"
    "RazorPayments_db"
    "MANO-ERP"
)

# In-repo backup path & retention
BACKUP_DIR="${REPO_ROOT}/backups"
RETENTION_DAYS=7

# Enable automatic git push to GitHub from EC2
GIT_PUSH_BACKUP=true
GIT_REMOTE="origin"
GIT_BRANCH="main"
```

### 2. Verify System Health
Run the diagnostic script to ensure database reachability and CLI tool requirements:
```bash
./scripts/verify_backup.sh
```

---

## ⏰ Automated Daily Backup & GitHub Sync

### Manual Run
Run a backup snapshot manually at any time:
```bash
./scripts/backup.sh
```

To skip git push or S3 sync during a manual run:
```bash
./scripts/backup.sh --no-git
./scripts/backup.sh --no-s3
```

### Automated Midnight Cron Job (EC2 / Server)
To run the backup and GitHub push automatically every midnight (**00:00 / 12:00 AM**):

1. Open crontab:
   ```bash
   crontab -e
   ```
2. Add the following line (adjust path to your repository location on EC2, e.g. `/var/www/mano-db-backups`):
   ```cron
   # Daily Mano MySQL Backup & GitHub Sync at 00:00 (Midnight)
   0 0 * * * cd /var/www/mano-db-backups && ./scripts/backup.sh >> logs/cron.log 2>&1
   ```

---

## 🔄 Disaster Recovery Runbook

### Case 1: Total Disaster Recovery (Full Server Rebuild)
If the server or MySQL database is wiped clean:
1. Clone this repository on the new server or run `git pull`:
   ```bash
   git clone <repo_url> mano-db-backups
   cd mano-db-backups
   ```
2. Setup `config/backup.conf` with the new MySQL root/admin credentials.
3. Run 1-command total restore:
   ```bash
   ./scripts/restore.sh latest
   ```
   *This automatically uncompresses all database dumps, re-creates each database (`CREATE DATABASE IF NOT EXISTS`), applies all schemas, triggers, routines, and populates all data.*

To restore a specific timestamped snapshot:
```bash
./scripts/restore.sh backups/snapshots/mano_db_snapshot_2026-08-31_000000.tar.gz
```

### Case 2: Single Database Rollback
If only one database needs to be restored (e.g. `MANO-ERP`):
```bash
# Restore latest dump for MANO-ERP
./scripts/restore.sh MANO-ERP

# Or restore specific dump file
./scripts/restore.sh MANO-ERP backups/latest/MANO-ERP.sql.gz
```

---

## ☁️ Amazon S3 Off-site Backup

If you also wish to push backups to Amazon S3:

1. Enable S3 in `config/backup.conf`:
   ```bash
   S3_ENABLED=true
   S3_BUCKET="mano-db-backups"
   S3_REGION="us-east-1"
   S3_PREFIX="daily"
   ```
2. Download backups from S3 on a disaster recovery machine:
   ```bash
   # List available S3 backups
   ./scripts/s3_download.sh --list

   # Download latest snapshot
   ./scripts/s3_download.sh latest
   ```

---

## 🛡️ Security Best Practices
- `config/backup.conf` contains sensitive credentials and is strictly **gitignored**. Never force-add it to version control.
- `config/backup.conf` should always have permissions set to `chmod 600`.
- All SQL dumps are compressed with `gzip` before staging and pushing.
