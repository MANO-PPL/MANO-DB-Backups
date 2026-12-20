#!/usr/bin/env bash
# ==============================================================================
# Script: backup.sh
# Purpose: Tiered MySQL backups (hourly / daily / weekly) on India time, with
#          short local retention on the server and off-site copies in Amazon S3.
#
# Tiers (decided automatically from the India time of the run):
#   - 00:xx IST on WEEKLY_BACKUP_DAY -> weekly (also counts as that day's daily)
#   - 00:xx IST on other days        -> daily
#   - any other hour                 -> hourly
#
# Local (server) retention:  hourly 48h (EC2 only). Daily/weekly removed from EC2 after S3 upload succeeds.
# S3 retention:              enforced by S3 lifecycle rules (config/s3-lifecycle.json):
#                            daily 7 days (1 week), weekly 30 days (1 month).
# ==============================================================================

set -euo pipefail

# Ensure cron finds mysql/mysqldump (/usr/local/mysql/bin) and aws (/usr/local/bin)
export PATH="/usr/local/mysql/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# 1. Determine Repository Root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 2. Load Configuration
CONFIG_FILE="${REPO_ROOT}/config/backup.conf"
if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "❌ [ERROR] Configuration file not found: ${CONFIG_FILE}"
    echo "👉 Please copy 'config/backup.conf.example' to 'config/backup.conf' and fill in your details."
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

# 3. Setup Defaults
BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
LOG_DIR="${LOG_DIR:-${REPO_ROOT}/logs}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/backup.log}"
BACKUP_TZ="${BACKUP_TZ:-Asia/Kolkata}"
WEEKLY_BACKUP_DAY="${WEEKLY_BACKUP_DAY:-7}"            # 1=Monday ... 7=Sunday
LOCAL_KEEP_HOURLY_HOURS="${LOCAL_KEEP_HOURLY_HOURS:-48}"
LOCAL_KEEP_DAILY_DAYS="${LOCAL_KEEP_DAILY_DAYS:-7}"
S3_ENABLED="${S3_ENABLED:-false}"
S3_PREFIX="${S3_PREFIX:-snapshots}"
AWS_PROFILE="${AWS_PROFILE:-}"

# All dates, file names and log lines use India time, whatever the server's time zone is.
export TZ="${BACKUP_TZ}"

mkdir -p "${BACKUP_DIR}/latest" "${BACKUP_DIR}/snapshots/hourly" "${LOG_DIR}"

# 4. CLI Argument Parsing
SKIP_S3=false
TIER="auto"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-s3)
            SKIP_S3=true
            ;;
        --tier)
            TIER="${2:-}"
            shift
            ;;
        --help|-h)
            echo "Usage: ./backup.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --tier hourly|daily|weekly   Force a tier (default: chosen from India time)"
            echo "  --no-s3                      Skip Amazon S3 upload"
            echo "  --help, -h                   Display this help message"
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1 (see --help)"
            exit 1
            ;;
    esac
    shift
done

# 5. Logging Helpers
log() {
    local level="$1"
    shift
    local log_line
    log_line="[$(date '+%Y-%m-%d %H:%M:%S %Z')] [${level}] $*"
    echo -e "${log_line}"
    echo "${log_line}" >> "${LOG_FILE}"
}

log_info()    { log "INFO" "ℹ️  $*"; }
log_success() { log "SUCCESS" "✅ $*"; }
log_warn()    { log "WARN" "⚠️  $*"; }
log_error()   { log "ERROR" "❌ $*"; }

# 6. Prevent overlapping runs (e.g. a slow dump still running when the next hour starts)
exec 9>"${LOG_DIR}/backup.lock"
if ! flock -n 9; then
    log_warn "Another backup is still running. Skipping this run."
    exit 0
fi

# 7. Decide the tier
if [[ "${TIER}" == "auto" ]]; then
    if [[ "$(date +%H)" == "00" ]]; then
        if [[ "$(date +%u)" == "${WEEKLY_BACKUP_DAY}" ]]; then
            TIER="weekly"
        else
            TIER="daily"
        fi
    else
        TIER="hourly"
    fi
fi

case "${TIER}" in
    hourly) KEEP_LOCAL=true;  S3_TIERS=() ;;                 # EC2 only (48h)
    daily)  KEEP_LOCAL=false; S3_TIERS=("daily") ;;          # S3 only (7d)
    weekly) KEEP_LOCAL=false; S3_TIERS=("weekly") ;;        # S3 only (30d weekly)
    *)
        log_error "Invalid tier '${TIER}'. Use hourly, daily or weekly."
        exit 1
        ;;
esac

log_info "================================================================"
log_info "Starting Mano MySQL Backup (${TIER})"
log_info "================================================================"

START_TIME=$(date +%s)
TIMESTAMP="$(date +'%Y-%m-%d_%H%M')"
SNAPSHOT_NAME="mano_db_snapshot_${TIMESTAMP}_${TIER}"
if [[ "${KEEP_LOCAL}" == "true" ]]; then
    SNAPSHOT_ARCHIVE="${BACKUP_DIR}/snapshots/hourly/${SNAPSHOT_NAME}.tar.gz"
else
    SNAPSHOT_ARCHIVE="${BACKUP_DIR}/.tmp_${SNAPSHOT_NAME}.tar.gz"
fi
STAGE_DIR="${BACKUP_DIR}/.staging_${TIMESTAMP}"

mkdir -p "${STAGE_DIR}"

# Verify required CLI tools are available before connecting to MySQL
for cmd in mysql mysqldump gzip tar; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "Required command '${cmd}' not found (PATH=${PATH})."
        rm -rf "${STAGE_DIR}"
        exit 1
    fi
done

# Test database connectivity
log_info "Testing MySQL connection to ${DB_HOST}:${DB_PORT}..."
MYSQL_ERR=""
if ! MYSQL_ERR=$(mysql --defaults-extra-file="${MYSQL_CNF}" --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" -e "SELECT 1;" 2>&1 >/dev/null); then
    log_error "Failed to connect to MySQL database at ${DB_HOST}:${DB_PORT}."
    if [[ -n "${MYSQL_ERR}" ]]; then
        log_error "MySQL error: ${MYSQL_ERR}"
    fi
    rm -rf "${STAGE_DIR}"
    exit 1
fi
log_success "MySQL connection successful."

# 8. Execute Dumps for Each Database
DUMP_COUNT=0
FAILED_DBS=()
S3_FAILED=false
TOTAL_DBS=${#DATABASES[@]}

log_info "Backing up ${TOTAL_DBS} database(s): ${DATABASES[*]}"

for db in "${DATABASES[@]}"; do
    DB_START=$(date +%s)
    DUMP_FILE="${STAGE_DIR}/${db}.sql.gz"

    log_info "Dumping database '${db}'..."

    # The dump deliberately contains no DROP/CREATE DATABASE or USE statements,
    # so it can only be loaded into a database chosen at restore time.
    if mysqldump \
        --defaults-extra-file="${MYSQL_CNF}" --host="${DB_HOST}" \
        --port="${DB_PORT}" \
        --user="${DB_USER}" \
        --single-transaction \
        --quick \
        --routines \
        --triggers \
        --events \
        --no-tablespaces \
        "${db}" \
        | gzip -c > "${DUMP_FILE}"; then

        DB_DURATION=$(( $(date +%s) - DB_START ))
        FILE_SIZE=$(du -h "${DUMP_FILE}" | awk '{print $1}')

        # Copy to latest directory for quick single DB restores
        cp "${DUMP_FILE}" "${BACKUP_DIR}/latest/${db}.sql.gz"

        log_success "Database '${db}' backed up successfully (${FILE_SIZE}, ${DB_DURATION}s)."
        DUMP_COUNT=$((DUMP_COUNT + 1))
    else
        log_error "Failed to dump database '${db}'!"
        rm -f "${DUMP_FILE}"
        FAILED_DBS+=("${db}")
    fi
done

if [[ ${DUMP_COUNT} -eq 0 ]]; then
    log_error "No databases were successfully dumped. Aborting snapshot creation."
    rm -rf "${STAGE_DIR}"
    exit 1
fi

# 9. Package Snapshot Archive
log_info "Packaging dumps into ${SNAPSHOT_NAME}.tar.gz..."
tar -czf "${SNAPSHOT_ARCHIVE}" -C "${STAGE_DIR}" .
SNAPSHOT_SIZE=$(du -h "${SNAPSHOT_ARCHIVE}" | awk '{print $1}')
log_success "Snapshot archive created: ${SNAPSHOT_ARCHIVE} (${SNAPSHOT_SIZE})"
rm -rf "${STAGE_DIR}"

# 10. Amazon S3 Upload (daily and weekly tiers only)
# A daily/weekly copy that did not fully reach S3 stays on EC2 in snapshots/
# (removed after LOCAL_KEEP_DAILY_DAYS). The run still exits 1.
keep_on_server() {
    local kept="${BACKUP_DIR}/snapshots/${SNAPSHOT_NAME}.tar.gz"
    mv "${SNAPSHOT_ARCHIVE}" "${kept}"
    SNAPSHOT_ARCHIVE="${kept}"
    log_warn "Not fully in S3, so the ${TIER} copy is kept on EC2 for ${LOCAL_KEEP_DAILY_DAYS} days: ${kept}"
}

if [[ ${#S3_TIERS[@]} -gt 0 ]]; then
    if [[ "${S3_ENABLED}" == "true" && "${SKIP_S3}" == "false" ]]; then
        if command -v aws >/dev/null 2>&1; then
            AWS_ARGS=()
            if [[ -n "${AWS_PROFILE}" ]]; then
                AWS_ARGS=(--profile "${AWS_PROFILE}")
            fi
            for s3_tier in "${S3_TIERS[@]}"; do
                S3_URI="s3://${S3_BUCKET}/${S3_PREFIX}/${s3_tier}/${SNAPSHOT_NAME}.tar.gz"
                log_info "Uploading to ${S3_URI}..."
                if aws ${AWS_ARGS[@]+"${AWS_ARGS[@]}"} s3 cp "${SNAPSHOT_ARCHIVE}" "${S3_URI}" --region "${S3_REGION}" --only-show-errors; then
                    log_success "Uploaded to ${S3_URI}"
                else
                    log_error "Amazon S3 upload failed: ${S3_URI}"
                    S3_FAILED=true
                fi
            done
        else
            log_error "AWS CLI not found, so the snapshot was NOT uploaded to S3."
            S3_FAILED=true
        fi

        # Daily/weekly copies live in S3 only: remove the one on EC2 once it is uploaded.
        if [[ "${KEEP_LOCAL}" == "false" ]]; then
            if [[ "${S3_FAILED}" == "false" ]]; then
                rm -f "${SNAPSHOT_ARCHIVE}"
                log_info "Removed temporary ${TIER} copy (stored in S3): $(basename "${SNAPSHOT_ARCHIVE}")"
            else
                keep_on_server
            fi
        fi
    else
        if [[ "${KEEP_LOCAL}" == "false" ]]; then
            S3_FAILED=true
            log_error "S3 upload is disabled/skipped for S3-only tier '${TIER}'."
            keep_on_server
        else
            log_info "S3 upload skipped for ${TIER} tier."
        fi
    fi
else
    log_info "Tier '${TIER}' is stored on EC2 only (S3 upload skipped)."
fi

# 11. Local retention: keep only hourly copies on EC2 (plus downloads/).
#     hourly: LOCAL_KEEP_HOURLY_HOURS, downloads/old layout: LOCAL_KEEP_DAILY_DAYS.
prune_local() {
    local dir="$1"
    local max_minutes="$2"
    local old_file
    while IFS= read -r old_file; do
        [[ -z "${old_file}" ]] && continue
        rm -f "${old_file}"
        log_info "Pruned expired local snapshot: $(basename "${old_file}")"
    done < <(find "${dir}" -maxdepth 1 -type f -name "mano_db_snapshot_*.tar.gz" -mmin +"${max_minutes}" -print)
}

log_info "Applying local retention (hourly ${LOCAL_KEEP_HOURLY_HOURS}h, downloads ${LOCAL_KEEP_DAILY_DAYS} days)..."
prune_local "${BACKUP_DIR}/snapshots/hourly" $(( LOCAL_KEEP_HOURLY_HOURS * 60 ))
# Daily/weekly copies that did not reach S3, and the older layout (directly under snapshots/).
prune_local "${BACKUP_DIR}/snapshots" $(( LOCAL_KEEP_DAILY_DAYS * 24 * 60 ))
# Snapshots downloaded from S3 for a restore also follow the fallback rule.
if [[ -d "${BACKUP_DIR}/downloads" ]]; then
    prune_local "${BACKUP_DIR}/downloads" $(( LOCAL_KEEP_DAILY_DAYS * 24 * 60 ))
fi

# 12. Completion Summary
TOTAL_DURATION=$(( $(date +%s) - START_TIME ))

log_info "================================================================"
if [[ ${#FAILED_DBS[@]} -eq 0 && "${S3_FAILED}" == "false" ]]; then
    log_success "Backup (${TIER}) finished successfully in ${TOTAL_DURATION}s!"
else
    log_error "Backup (${TIER}) finished WITH ERRORS in ${TOTAL_DURATION}s!"
    if [[ ${#FAILED_DBS[@]} -gt 0 ]]; then
        log_error "Databases that failed to dump: ${FAILED_DBS[*]}"
    fi
    if [[ "${S3_FAILED}" == "true" ]]; then
        log_error "The snapshot was not fully uploaded to S3."
    fi
fi
log_info "Snapshot: ${SNAPSHOT_ARCHIVE} (${SNAPSHOT_SIZE})"
log_info "Databases Backed Up: ${DUMP_COUNT}/${TOTAL_DBS}"
log_info "================================================================"

# Exit non-zero on any failure so cron and monitoring can notice it.
if [[ ${#FAILED_DBS[@]} -gt 0 || "${S3_FAILED}" == "true" ]]; then
    exit 1
fi
