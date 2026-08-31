#!/usr/bin/env bash
# ==============================================================================
# Script: backup.sh
# Purpose: Automated MySQL multi-database backup, compression, retention pruning,
#          Git commit & push to GitHub, and optional Amazon S3 synchronization.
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

# 3. Setup Default Paths
BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
LOG_DIR="${LOG_DIR:-${REPO_ROOT}/logs}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/backup.log}"
RETENTION_DAYS="${RETENTION_DAYS:-7}"
GIT_PUSH_BACKUP="${GIT_PUSH_BACKUP:-false}"
GIT_REMOTE="${GIT_REMOTE:-origin}"
GIT_BRANCH="${GIT_BRANCH:-main}"
S3_ENABLED="${S3_ENABLED:-false}"

mkdir -p "${BACKUP_DIR}" "${LOG_DIR}" "${BACKUP_DIR}/latest" "${BACKUP_DIR}/snapshots"

# 4. CLI Argument Parsing
SKIP_GIT=false
SKIP_S3=false

for arg in "$@"; do
    case "${arg}" in
        --no-git)
            SKIP_GIT=true
            shift
            ;;
        --no-s3)
            SKIP_S3=true
            shift
            ;;
        --help|-h)
            echo "Usage: ./backup.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --no-git    Skip automated Git commit and push"
            echo "  --no-s3     Skip Amazon S3 upload"
            echo "  --help, -h  Display this help message"
            exit 0
            ;;
    esac
done

# 5. Logging Helpers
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

# 6. Pre-flight Checks
log_info "================================================================"
log_info "Starting Mano MySQL Backup Workflow"
log_info "================================================================"

START_TIME=$(date +%s)
DATE_TAG="$(date +'%Y-%m-%d')"
TIMESTAMP="$(date +'%Y-%m-%d_%H%M%S')"
SNAPSHOT_NAME="mano_db_snapshot_${TIMESTAMP}"
SNAPSHOT_ARCHIVE="${BACKUP_DIR}/snapshots/${SNAPSHOT_NAME}.tar.gz"
STAGE_DIR="${BACKUP_DIR}/.staging_${TIMESTAMP}"

mkdir -p "${STAGE_DIR}"

# Test database connectivity
log_info "Testing MySQL connection to ${DB_HOST}:${DB_PORT} as user '${DB_USER}'..."
if ! mysql --host="${DB_HOST}" --port="${DB_PORT}" --user="${DB_USER}" --password="${DB_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
    log_error "Failed to connect to MySQL database at ${DB_HOST}:${DB_PORT}."
    rm -rf "${STAGE_DIR}"
    exit 1
fi
log_success "MySQL connection successful."

# 7. Execute Dumps for Each Database
DUMP_COUNT=0
TOTAL_DBS=${#DATABASES[@]}

log_info "Backing up ${TOTAL_DBS} database(s): ${DATABASES[*]}"

for db in "${DATABASES[@]}"; do
    DB_START=$(date +%s)
    DUMP_FILE="${STAGE_DIR}/${db}.sql.gz"
    
    log_info "Dumping database '${db}'..."
    
    # mysqldump with single-transaction, quick, routines, triggers, events, and database recreate headers
    if mysqldump \
        --host="${DB_HOST}" \
        --port="${DB_PORT}" \
        --user="${DB_USER}" \
        --password="${DB_PASS}" \
        --single-transaction \
        --quick \
        --routines \
        --triggers \
        --events \
        --no-tablespaces \
        --databases "${db}" \
        --add-drop-database \
        | gzip -c > "${DUMP_FILE}"; then
        
        DB_END=$(date +%s)
        DB_DURATION=$((DB_END - DB_START))
        FILE_SIZE=$(du -h "${DUMP_FILE}" | awk '{print $1}')
        
        # Copy to latest directory for quick single DB restores
        cp "${DUMP_FILE}" "${BACKUP_DIR}/latest/${db}.sql.gz"
        
        log_success "Database '${db}' backed up successfully (${FILE_SIZE}, ${DB_DURATION}s)."
        DUMP_COUNT=$((DUMP_COUNT + 1))
    else
        log_error "Failed to dump database '${db}'!"
    fi
done

if [[ ${DUMP_COUNT} -eq 0 ]]; then
    log_error "No databases were successfully dumped. Aborting snapshot creation."
    rm -rf "${STAGE_DIR}"
    exit 1
fi

# 8. Package Snapshot Archive
log_info "Packaging all database dumps into snapshot archive: ${SNAPSHOT_NAME}.tar.gz..."
tar -czf "${SNAPSHOT_ARCHIVE}" -C "${STAGE_DIR}" .
SNAPSHOT_SIZE=$(du -h "${SNAPSHOT_ARCHIVE}" | awk '{print $1}')
log_success "Snapshot archive created: ${SNAPSHOT_ARCHIVE} (${SNAPSHOT_SIZE})"

# Clean up staging directory
rm -rf "${STAGE_DIR}"

# 9. Apply Rolling Retention Policy (7 Days)
log_info "Applying local rolling retention policy (${RETENTION_DAYS} days)..."
DELETED_FILES=$(find "${BACKUP_DIR}/snapshots" -type f -name "mano_db_snapshot_*.tar.gz" -mtime +"${RETENTION_DAYS}" -print)
if [[ -n "${DELETED_FILES}" ]]; then
    echo "${DELETED_FILES}" | while read -r old_file; do
        rm -f "${old_file}"
        log_info "Pruned expired snapshot: $(basename "${old_file}")"
    done
else
    log_info "No expired snapshots older than ${RETENTION_DAYS} days to prune."
fi

# 10. Automated Git Push to GitHub
if [[ "${GIT_PUSH_BACKUP}" == "true" && "${SKIP_GIT}" == "false" ]]; then
    log_info "Synchronizing backups with Git repository..."
    cd "${REPO_ROOT}"
    
    if command -v git >/dev/null 2>&1 && [[ -d "${REPO_ROOT}/.git" ]]; then
        git add "${BACKUP_DIR}/"
        
        if git diff --staged --quiet; then
            log_info "No backup file changes detected to commit."
        else
            COMMIT_MSG="chore(backup): automated snapshot ${TIMESTAMP} (${DUMP_COUNT}/${TOTAL_DBS} databases)"
            git commit -m "${COMMIT_MSG}"
            log_info "Committed backup snapshot to Git."
            
            # Check if remote exists before attempting push
            if git remote | grep -q "^${GIT_REMOTE}$"; then
                log_info "Pushing backup commit to ${GIT_REMOTE}/${GIT_BRANCH}..."
                if git push "${GIT_REMOTE}" "${GIT_BRANCH}"; then
                    log_success "Successfully pushed backup to GitHub (${GIT_REMOTE}/${GIT_BRANCH})."
                else
                    log_warn "Git push failed! Please check your SSH keys or GitHub credentials on this server."
                fi
            else
                log_warn "Git remote '${GIT_REMOTE}' not configured yet. Committed locally. Run 'git remote add ${GIT_REMOTE} <url>' to enable auto-push."
            fi
        fi
    else
        log_warn "Git repository not initialized in ${REPO_ROOT} or git not installed. Skipping Git push."
    fi
fi

# 11. Amazon S3 Upload (If Enabled)
if [[ "${S3_ENABLED}" == "true" && "${SKIP_S3}" == "false" ]]; then
    log_info "Uploading snapshot archive to Amazon S3 (s3://${S3_BUCKET}/${S3_PREFIX}/)..."
    if command -v aws >/dev/null 2>&1; then
        AWS_CMD="aws"
        if [[ -n "${AWS_PROFILE}" ]]; then
            AWS_CMD="aws --profile ${AWS_PROFILE}"
        fi
        
        if ${AWS_CMD} s3 cp "${SNAPSHOT_ARCHIVE}" "s3://${S3_BUCKET}/${S3_PREFIX}/${SNAPSHOT_NAME}.tar.gz" --region "${S3_REGION}"; then
            log_success "Uploaded to Amazon S3: s3://${S3_BUCKET}/${S3_PREFIX}/${SNAPSHOT_NAME}.tar.gz"
        else
            log_error "Amazon S3 upload failed!"
        fi
    else
        log_warn "AWS CLI not found. Skipping S3 upload."
    fi
fi

# 12. Completion Summary
END_TIME=$(date +%s)
TOTAL_DURATION=$((END_TIME - START_TIME))

log_info "================================================================"
log_success "Backup finished successfully in ${TOTAL_DURATION}s!"
log_info "Snapshot: ${SNAPSHOT_ARCHIVE} (${SNAPSHOT_SIZE})"
log_info "Databases Backed Up: ${DUMP_COUNT}/${TOTAL_DBS}"
log_info "Latest individual dumps available at: ${BACKUP_DIR}/latest/"
log_info "================================================================"
