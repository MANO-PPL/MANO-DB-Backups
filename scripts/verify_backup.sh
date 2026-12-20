#!/usr/bin/env bash
# ==============================================================================
# Script: verify_backup.sh
# Purpose: System diagnostic tool to test MySQL connectivity, S3 permissions,
#          backup directory health, and backup archive integrity.
# ==============================================================================

set -euo pipefail

# Ensure non-interactive shells/cron find mysql/mysqldump and aws
export PATH="/usr/local/mysql/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONFIG_FILE="${REPO_ROOT}/config/backup.conf"
if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "❌ [ERROR] Configuration file not found: ${CONFIG_FILE}"
    echo "👉 Please copy 'config/backup.conf.example' to 'config/backup.conf'."
    exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# Pass the MySQL password through a private temporary options file instead of
# the command line, where other users on the server could see it with `ps`.
MYSQL_CNF="$(mktemp)"
chmod 600 "${MYSQL_CNF}"
trap 'rm -f "${MYSQL_CNF}"' EXIT
_escaped_pass="${DB_PASS//\\/\\\\}"
_escaped_pass="${_escaped_pass//\"/\\\"}"
printf '[client]\npassword="%s"\n' "${_escaped_pass}" > "${MYSQL_CNF}"
unset _escaped_pass

BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
S3_BUCKET="${S3_BUCKET:-mano-db-backups}"
S3_REGION="${S3_REGION:-us-east-1}"
S3_PREFIX="${S3_PREFIX:-snapshots}"

echo "================================================================"
echo "🔍 Mano Backup System - Diagnostic & Health Check"
echo "================================================================"

PASSED=0
FAILED=0

check_pass() {
    echo "✅ [PASS] $1"
    PASSED=$((PASSED + 1))
}

check_fail() {
    echo "❌ [FAIL] $1"
    FAILED=$((FAILED + 1))
}

# 1. Check Required CLI Tools
echo ""
echo "--- 1. CLI Tools Availability ---"
for cmd in bash mysql mysqldump gzip tar flock; do
    if command -v "${cmd}" >/dev/null 2>&1; then
        check_pass "Command '${cmd}' is installed ($(command -v "${cmd}"))"
    else
        check_fail "Command '${cmd}' is MISSING from PATH."
    fi
done

# 2. Check Database Connection & Target DBs
echo ""
echo "--- 2. Database Connectivity ---"
MYSQL_ERR=""
if MYSQL_ERR=$(mysql --defaults-extra-file="${MYSQL_CNF}" --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" -e "SELECT 1;" 2>&1 >/dev/null); then
    check_pass "Connected to MySQL server at ${DB_HOST}:${DB_PORT} as '${DB_USER}'"
    
    for db in "${DATABASES[@]}"; do
        if mysql --defaults-extra-file="${MYSQL_CNF}" --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" -e "USE \`${db}\`;" >/dev/null 2>&1; then
            check_pass "Database '${db}' exists and is accessible"
        else
            check_fail "Database '${db}' NOT found or inaccessible on server"
        fi
    done
else
    check_fail "Failed to connect to MySQL at ${DB_HOST}:${DB_PORT}${MYSQL_ERR:+ (${MYSQL_ERR})}"
fi

# 3. Check Directory Permissions
echo ""
echo "--- 3. Local Backup Storage ---"
if [[ -d "${BACKUP_DIR}" && -w "${BACKUP_DIR}" ]]; then
    check_pass "Backup directory exists and is writable: ${BACKUP_DIR}"
else
    check_fail "Backup directory missing or not writable: ${BACKUP_DIR}"
fi

# 4. Check Existing Backup Archives Integrity
echo ""
echo "--- 4. Existing Snapshot Integrity Check ---"
SNAPSHOTS=($(find "${BACKUP_DIR}/snapshots" -type f -name "mano_db_snapshot_*.tar.gz" 2>/dev/null || true))
if [[ ${#SNAPSHOTS[@]} -gt 0 ]]; then
    echo "Found ${#SNAPSHOTS[@]} snapshot archive(s). Testing latest..."
    LATEST_SNAPSHOT=$(echo "${SNAPSHOTS[@]}" | tr ' ' '\n' | sort | tail -n 1)
    if tar -tzf "${LATEST_SNAPSHOT}" >/dev/null 2>&1; then
        check_pass "Snapshot archive integrity verified: $(basename "${LATEST_SNAPSHOT}")"
    else
        check_fail "Snapshot archive corrupted: $(basename "${LATEST_SNAPSHOT}")"
    fi
else
    echo "ℹ️  No snapshot archives present yet in ${BACKUP_DIR}/snapshots/ (run ./scripts/backup.sh first)."
fi

# 5. Check Amazon S3 Connectivity (If Enabled)
echo ""
echo "--- 5. Amazon S3 Configuration ---"
if [[ "${S3_ENABLED:-false}" == "true" ]]; then
    if command -v aws >/dev/null 2>&1; then
        AWS_CMD="aws"
        if [[ -n "${AWS_PROFILE:-}" ]]; then
            AWS_CMD="aws --profile ${AWS_PROFILE}"
        fi
        
        if ${AWS_CMD} s3 ls "s3://${S3_BUCKET}/" --region "${S3_REGION}" >/dev/null 2>&1; then
            check_pass "Successfully authenticated and connected to S3 bucket 's3://${S3_BUCKET}'"
        else
            check_fail "Failed to connect to S3 bucket 's3://${S3_BUCKET}'"
        fi
    else
        check_fail "AWS CLI is required when S3_ENABLED=true."
    fi
else
    echo "ℹ️  S3 Offsite backup is disabled in config (S3_ENABLED=false)."
fi

echo ""
echo "================================================================"
echo "Diagnostics Complete: ${PASSED} Passed, ${FAILED} Failed"
echo "================================================================"

if [[ ${FAILED} -gt 0 ]]; then
    exit 1
fi
