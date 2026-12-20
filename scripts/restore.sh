#!/usr/bin/env bash
# ==============================================================================
# Script: restore.sh
# Purpose: Restore backups into NEW, parallel databases. This script never drops,
#          overwrites or writes into an existing database, so the live databases
#          are never touched. Switching an app over to a restored copy is a
#          separate, manual decision.
# ==============================================================================

set -euo pipefail

# Ensure non-interactive shells/cron find mysql and standard CLI tools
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
TEMP_EXTRACT_DIR=""
cleanup() {
    rm -f "${MYSQL_CNF}"
    if [[ -n "${TEMP_EXTRACT_DIR}" ]]; then
        rm -rf "${TEMP_EXTRACT_DIR}"
    fi
}
trap cleanup EXIT
_escaped_pass="${DB_PASS//\\/\\\\}"
_escaped_pass="${_escaped_pass//\"/\\\"}"
printf '[client]\npassword="%s"\n' "${_escaped_pass}" > "${MYSQL_CNF}"
unset _escaped_pass

BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
LOG_DIR="${LOG_DIR:-${REPO_ROOT}/logs}"
RESTORE_LOG_FILE="${LOG_DIR}/restore.log"
export TZ="${BACKUP_TZ:-Asia/Kolkata}"

mkdir -p "${LOG_DIR}"

# 3. Logging Helpers
log() {
    local level="$1"
    shift
    local log_line
    log_line="[$(date '+%Y-%m-%d %H:%M:%S %Z')] [${level}] $*"
    echo -e "${log_line}"
    echo "${log_line}" >> "${RESTORE_LOG_FILE}"
}

log_info()    { log "INFO" "ℹ️  $*"; }
log_success() { log "SUCCESS" "✅ $*"; }
log_warn()    { log "WARN" "⚠️  $*"; }
log_error()   { log "ERROR" "❌ $*"; }

# 4. Usage Helper
show_usage() {
    cat << 'EOF'
Mano Restore Utility (restores into NEW databases, never touches live ones)

Usage:
  1. Restore every database from a snapshot archive:
     ./restore.sh latest
     ./restore.sh <path/to/snapshot.tar.gz>
     Each database <db> is restored into a new database <db>_restored_<YYYYMMDD_HHMM>.

  2. Restore one database:
     ./restore.sh <database_name> [path/to/database.sql.gz] [--target NEW_DB_NAME]
     Default source: backups/latest/<database_name>.sql.gz
     Default target: <database_name>_restored_<YYYYMMDD_HHMM>

Options:
  --target NAME  Name of the new database (single-database mode only). Must not exist yet.
  --help, -h     Display this help documentation

Examples:
  ./restore.sh latest
  ./restore.sh backups/snapshots/daily/mano_db_snapshot_2026-12-11_0000_daily.tar.gz
  ./restore.sh MANO-ERP
  ./restore.sh MANO-ERP backups/latest/MANO-ERP.sql.gz --target MANO-ERP_check
EOF
}

# 5. Parse Arguments
TARGET_NAME=""
POSITIONAL_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            TARGET_NAME="${2:-}"
            shift
            ;;
        --force|-f)
            # Kept for compatibility: restores never overwrite anything, so there is nothing to force.
            ;;
        --help|-h)
            show_usage
            exit 0
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            ;;
    esac
    shift
done

if [[ ${#POSITIONAL_ARGS[@]} -eq 0 ]]; then
    show_usage
    exit 1
fi

TARGET_1="${POSITIONAL_ARGS[0]:-}"
TARGET_2="${POSITIONAL_ARGS[1]:-}"
RESTORE_STAMP="$(date +'%Y%m%d_%H%M')"

mysql_cmd() {
    mysql --defaults-extra-file="${MYSQL_CNF}" --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" "$@"
}

# Verify required CLI tools are available before connecting to MySQL
for cmd in mysql gzip tar; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "Required command '${cmd}' not found (PATH=${PATH})."
        exit 1
    fi
done

# Test database connectivity
log_info "Verifying connection to MySQL at ${DB_HOST}:${DB_PORT}..."
MYSQL_ERR=""
if ! MYSQL_ERR=$(mysql_cmd -e "SELECT 1;" 2>&1 >/dev/null); then
    log_error "Failed to connect to MySQL database at ${DB_HOST}:${DB_PORT}. Please ensure MySQL service is running."
    if [[ -n "${MYSQL_ERR}" ]]; then
        log_error "MySQL error: ${MYSQL_ERR}"
    fi
    exit 1
fi
log_success "MySQL connection established."

# Returns 0 if a database with this name already exists (name is validated before this is called).
database_exists() {
    local name="$1"
    local count
    count=$(mysql_cmd -N -e "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '${name}';")
    [[ "${count}" != "0" ]]
}

# Load a .sql.gz dump into a brand-new database. Refuses to run if the target exists.
# Any DROP DATABASE / CREATE DATABASE / USE lines (present in dumps made by older
# versions of backup.sh) are stripped, so the dump can only write into the new database.
restore_into_new_db() {
    local sql_file="$1"
    local source_db="$2"
    local target_db="$3"

    if [[ ! "${source_db}" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
        log_error "Unexpected source database name '${source_db}'."
        return 1
    fi
    if [[ ! "${target_db}" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
        log_error "Invalid target database name '${target_db}' (letters, digits, _ and - only, max 64)."
        return 1
    fi
    if database_exists "${target_db}"; then
        log_error "Database '${target_db}' already exists. Refusing to touch it; choose another --target."
        return 1
    fi

    log_info "Restoring [${source_db}] from '${sql_file}' into NEW database [${target_db}]..."
    mysql_cmd -e "CREATE DATABASE \`${target_db}\`;"

    # Rewrite references that name the source database explicitly (for example a
    # trigger or routine written as `MANO-ERP`.table), so they point at the new
    # database instead of the live one.
    if gzip -dc "${sql_file}" \
        | sed -E \
            -e '/^(\/\*![0-9]+ )?(DROP|CREATE) DATABASE /d' \
            -e '/^USE `/d' \
            -e "s/\`${source_db}\`\./\`${target_db}\`./g" \
            -e "s/(^|[^A-Za-z0-9_\$\`])${source_db}\./\1\`${target_db}\`./g" \
        | mysql_cmd --max-allowed-packet=512M "${target_db}"; then

        local table_count
        table_count=$(mysql_cmd -N -e \
            "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '${target_db}';" 2>/dev/null || echo "N/A")
        log_success "Restored [${source_db}] into [${target_db}] (tables: ${table_count}). Live database untouched."
        return 0
    else
        log_error "Failed to restore [${source_db}] into [${target_db}]. The partial database '${target_db}' was left for inspection; drop it manually when done."
        return 1
    fi
}

RESTORE_START=$(date +%s)

# --- Mode A: Single Database Restore ---
if [[ "${TARGET_1}" != *.tar.gz && "${TARGET_1}" != "latest" ]]; then
    DB_NAME="${TARGET_1}"
    SQL_DUMP="${TARGET_2:-${BACKUP_DIR}/latest/${DB_NAME}.sql.gz}"
    NEW_DB="${TARGET_NAME:-${DB_NAME}_restored_${RESTORE_STAMP}}"

    if [[ ! -f "${SQL_DUMP}" ]]; then
        log_error "Dump file not found: ${SQL_DUMP}"
        exit 1
    fi

    restore_into_new_db "${SQL_DUMP}" "${DB_NAME}" "${NEW_DB}"

# --- Mode B: Full Snapshot Archive ---
else
    if [[ -n "${TARGET_NAME}" ]]; then
        log_error "--target only works when restoring a single database."
        exit 1
    fi

    ARCHIVE_PATH="${TARGET_1}"

    if [[ "${ARCHIVE_PATH}" == "latest" ]]; then
        # Newest snapshot across all tiers (file names start with the timestamp).
        ARCHIVE_PATH=$(find "${BACKUP_DIR}/snapshots" -type f -name "mano_db_snapshot_*.tar.gz" \
            | awk -F/ '{print $NF "\t" $0}' | sort | tail -n 1 | cut -f2)
        if [[ -z "${ARCHIVE_PATH}" ]]; then
            log_error "No snapshot archive found in ${BACKUP_DIR}/snapshots/"
            exit 1
        fi
        log_info "Auto-detected latest snapshot archive: ${ARCHIVE_PATH}"
    fi

    if [[ ! -f "${ARCHIVE_PATH}" ]]; then
        log_error "Archive file not found: ${ARCHIVE_PATH}"
        exit 1
    fi

    TEMP_EXTRACT_DIR="$(mktemp -d)"
    log_info "Unpacking snapshot archive '${ARCHIVE_PATH}'..."
    tar -xzf "${ARCHIVE_PATH}" -C "${TEMP_EXTRACT_DIR}"

    shopt -s nullglob
    DUMP_FILES=("${TEMP_EXTRACT_DIR}"/*.sql.gz)
    shopt -u nullglob
    if [[ ${#DUMP_FILES[@]} -eq 0 ]]; then
        log_error "No .sql.gz database dumps found inside archive '${ARCHIVE_PATH}'."
        exit 1
    fi

    SUCCESS_COUNT=0
    TOTAL_COUNT=${#DUMP_FILES[@]}
    log_info "Found ${TOTAL_COUNT} database dump(s). Restoring each into a new database..."

    for dump_file in "${DUMP_FILES[@]}"; do
        source_db="$(basename "${dump_file}" .sql.gz)"
        if restore_into_new_db "${dump_file}" "${source_db}" "${source_db}_restored_${RESTORE_STAMP}"; then
            SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        fi
    done

    RESTORE_DURATION=$(( $(date +%s) - RESTORE_START ))
    log_info "================================================================"
    log_info "Restore finished in ${RESTORE_DURATION}s: ${SUCCESS_COUNT}/${TOTAL_COUNT} databases restored into *_restored_${RESTORE_STAMP}."
    log_info "Live databases were not touched."
    log_info "================================================================"

    if [[ ${SUCCESS_COUNT} -ne ${TOTAL_COUNT} ]]; then
        exit 1
    fi
fi
