#!/usr/bin/env bash
# ==============================================================================
# Script: restore.sh
# Purpose: 1-Command Total Disaster Recovery & Single Database Restoration.
# ==============================================================================

set -euo pipefail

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

BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
LOG_DIR="${LOG_DIR:-${REPO_ROOT}/logs}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/restore.log}"

mkdir -p "${LOG_DIR}"

# 3. Logging Helpers
log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local log_line="[${timestamp}] [${level}] ${msg}"
    echo -e "${log_line}"
    echo "${log_line}" >> "${LOG_FILE}"
}

log_info()    { log "INFO" "ℹ️  $*"; }
log_success() { log "SUCCESS" "✅ $*"; }
log_warn()    { log "WARN" "⚠️  $*"; }
log_error()   { log "ERROR" "❌ $*"; }

# 4. Usage Helper
show_usage() {
    cat << 'EOF'
Mano Disaster Recovery & Restore Utility

Usage:
  1. Restore full snapshot archive (Total Disaster Recovery):
     ./restore.sh <path/to/snapshot.tar.gz> [--force]
     ./restore.sh latest [--force]

  2. Restore single database:
     ./restore.sh <database_name> [path/to/database.sql.gz] [--force]
     ./restore.sh MANO-ERP [--force]

Options:
  --force, -f    Bypass confirmation prompt (Non-interactive mode)
  --help, -h     Display this help documentation

Examples:
  ./restore.sh backups/snapshots/mano_db_snapshot_2026-08-31_120000.tar.gz
  ./restore.sh MANO_Website_db backups/latest/MANO_Website_db.sql.gz --force
  ./restore.sh latest
EOF
}

# 5. Parse Arguments
FORCE=false
POSITIONAL_ARGS=()

for arg in "$@"; do
    case "${arg}" in
        --force|-f)
            FORCE=true
            ;;
        --help|-h)
            show_usage
            exit 0
            ;;
        *)
            POSITIONAL_ARGS+=("${arg}")
            ;;
    esac
done

if [[ ${#POSITIONAL_ARGS[@]} -eq 0 ]]; then
    show_usage
    exit 1
fi

TARGET_1="${POSITIONAL_ARGS[0]:-}"
TARGET_2="${POSITIONAL_ARGS[1]:-}"

# Test database connectivity
log_info "Verifying connection to MySQL at ${DB_HOST}:${DB_PORT} as '${DB_USER}'..."
if ! mysql --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" --password="${DB_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
    log_error "Failed to connect to MySQL database at ${DB_HOST}:${DB_PORT}. Please ensure MySQL service is running."
    exit 1
fi
log_success "MySQL connection established."

# 6. Determine Restore Mode
RESTORE_START=$(date +%s)

# Helper function to confirm dangerous action
confirm_action() {
    local target_desc="$1"
    if [[ "${FORCE}" != "true" ]]; then
        echo ""
        echo "🚨 WARNING: This will overwrite or recreate target database(s): [${target_desc}]"
        read -r -p "👉 Are you sure you want to proceed with restore? (yes/no): " confirmation
        if [[ "${confirmation}" != "yes" && "${confirmation}" != "y" ]]; then
            log_warn "Restore cancelled by user."
            exit 0
        fi
    fi
}

# Helper to execute sql dump import
import_sql_gz() {
    local sql_file="$1"
    local db_label="$2"
    log_info "Restoring [${db_label}] from '${sql_file}'..."
    
    if gzip -dc "${sql_file}" | mysql \
        --host="${DB_HOST}" \
        --port="${DB_PORT}" \
        --user="${DB_USER}" \
        --password="${DB_PASS}" \
        --max-allowed-packet=512M; then
        
        # Verify table count in database
        local table_count
        table_count=$(mysql --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" --password="${DB_PASS}" -N -e \
            "SELECT count(*) FROM information_schema.tables WHERE table_schema = '${db_label}';" 2>/dev/null || echo "N/A")
        log_success "Restored [${db_label}] successfully! (Tables found: ${table_count})"
        return 0
    else
        log_error "Failed to restore database [${db_label}] from '${sql_file}'!"
        return 1
    fi
}

# --- Mode A: Single Database Restore ---
if [[ -n "${TARGET_1}" && "${TARGET_1}" != *.tar.gz && "${TARGET_1}" != "latest" ]]; then
    DB_NAME="${TARGET_1}"
    SQL_DUMP="${TARGET_2}"
    
    if [[ -z "${SQL_DUMP}" ]]; then
        SQL_DUMP="${BACKUP_DIR}/latest/${DB_NAME}.sql.gz"
    fi
    
    if [[ ! -f "${SQL_DUMP}" ]]; then
        log_error "Dump file not found: ${SQL_DUMP}"
        exit 1
    fi
    
    confirm_action "${DB_NAME}"
    import_sql_gz "${SQL_DUMP}" "${DB_NAME}"

# --- Mode B: Full Snapshot Archive Disaster Recovery ---
else
    ARCHIVE_PATH="${TARGET_1}"
    
    if [[ "${ARCHIVE_PATH}" == "latest" ]]; then
        # Find latest snapshot in snapshots/
        ARCHIVE_PATH=$(find "${BACKUP_DIR}/snapshots" -type f -name "mano_db_snapshot_*.tar.gz" | sort | tail -n 1)
        if [[ -z "${ARCHIVE_PATH}" || ! -f "${ARCHIVE_PATH}" ]]; then
            log_error "No snapshot archive found in ${BACKUP_DIR}/snapshots/"
            exit 1
        fi
        log_info "Auto-detected latest snapshot archive: ${ARCHIVE_PATH}"
    fi
    
    if [[ ! -f "${ARCHIVE_PATH}" ]]; then
        log_error "Archive file not found: ${ARCHIVE_PATH}"
        exit 1
    fi
    
    confirm_action "ALL DATABASES in $(basename "${ARCHIVE_PATH}")"
    
    TEMP_EXTRACT_DIR="${BACKUP_DIR}/.restore_tmp_$(date +%s)"
    mkdir -p "${TEMP_EXTRACT_DIR}"
    
    log_info "Unpacking snapshot archive '${ARCHIVE_PATH}'..."
    tar -xzf "${ARCHIVE_PATH}" -C "${TEMP_EXTRACT_DIR}"
    
    DUMP_FILES=("${TEMP_EXTRACT_DIR}"/*.sql.gz)
    if [[ ${#DUMP_FILES[@]} -eq 0 || ! -f "${DUMP_FILES[0]}" ]]; then
        log_error "No .sql.gz database dumps found inside archive '${ARCHIVE_PATH}'."
        rm -rf "${TEMP_EXTRACT_DIR}"
        exit 1
    fi
    
    SUCCESS_COUNT=0
    TOTAL_COUNT=${#DUMP_FILES[@]}
    
    log_info "Found ${TOTAL_COUNT} database dump(s) inside archive. Beginning restoration..."
    
    for dump_file in "${DUMP_FILES[@]}"; do
        filename=$(basename "${dump_file}")
        db_guess="${filename%.sql.gz}"
        
        if import_sql_gz "${dump_file}" "${db_guess}"; then
            SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        fi
    done
    
    # Clean up extraction directory
    rm -rf "${TEMP_EXTRACT_DIR}"
    
    RESTORE_END=$(date +%s)
    RESTORE_DURATION=$((RESTORE_END - RESTORE_START))
    
    log_info "================================================================"
    log_success "Disaster recovery finished in ${RESTORE_DURATION}s!"
    log_info "Restored: ${SUCCESS_COUNT}/${TOTAL_COUNT} databases successfully."
    log_info "================================================================"
fi
