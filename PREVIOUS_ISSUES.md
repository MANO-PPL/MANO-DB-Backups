# Previous Backup Issues

## What Failed Before
- Cron could not find `mysql` or `mysqldump` because `/usr/local/mysql/bin` was missing from `PATH`.
- The script hid the real error message, so logs wrongly said MySQL failed to connect.
- The script did not check if required tools were installed before running.
- S3 backups were turned off in `config/backup.conf` on EC2.
- The S3 bucket `mano-db-backups` did not exist (`NoSuchBucket`).
- Cron could not find the `aws` tool because `/usr/local/bin` was missing from `PATH`.
- The old S3 prefix was `daily` instead of `snapshots`, so auto-delete rules would not match it.
- The 5th database (`MANO-SHEETS`) was missing from the backup list.
- The old script could report success even when a database dump or S3 upload failed.
- The old restore script could drop and overwrite a live database.
- The MySQL password was passed on the command line where other users could see it.
- The shared `dev_admin` password was leaked in git history.
- Old database dumps were committed to git before `.gitignore` was finished.
- There are no email or Slack alerts yet when a backup fails.

## Already Fixed in Commit `577822e`
- Backups now run in hourly, daily, and weekly tiers on India time.
- The script now stops with an error code if any database dump or S3 upload fails.
- Restores now always create a new database and never touch live data.
- The MySQL password is now read from a private temporary file instead of the command line.
- The feature that pushed database dumps to git has been removed.
- S3 retention rules are saved in `config/s3-lifecycle.json`.

## Fixed Locally (Not Committed Yet)
- All 4 scripts now set the full `PATH` so cron can find `mysql`, `mysqldump`, and `aws`.
- All 4 scripts now check required tools before running.
- All 4 scripts now show the real MySQL error message if a connection fails.
- `MANO-SHEETS` has been added to the database list.

## Still Left To Do
- Commit and push the local changes to GitHub.
- Create the S3 bucket (or confirm the real bucket name and region) and give EC2 access to it.
- Pull the latest code on EC2 after checking `git status`.
- Update `config/backup.conf` on EC2 with the new backup-only MySQL user, all 5 databases, `S3_ENABLED=true`, and `S3_PREFIX="snapshots"`.
- Apply `config/s3-lifecycle.json` to the S3 bucket once.
- Run `verify_backup.sh` and `backup.sh` on EC2 using cron's minimal `PATH`.
- Switch cron on EC2 to run every hour (`30 * * * *` for UTC or `0 * * * *` for IST).
- Replace and retire `dev_admin` on every MySQL server.
- Add failure alerts in the next phase.
