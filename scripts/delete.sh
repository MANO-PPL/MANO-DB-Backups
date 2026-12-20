#!/usr/bin/env bash
# ==============================================================================
# Script: delete.sh
# Purpose: Delete expired backup snapshots on EC2 (hourly/downloads) and in
#          Amazon S3 (daily/weekly) according to config/backup.conf.
# ==============================================================================

set -euo pipefail

# Ensure cron/non-interactive shells find aws (/usr/local/bin)
export PATH="/usr/local/mysql/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${REPO_ROOT}/config/backup.conf"
if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "❌ [ERROR] Configuration file not found: ${CONFIG_FILE}"
    exit 1
fi
# shellcheck source=/dev/null
source "${CONFIG_FILE}"
export TZ="${BACKUP_TZ}"

mkdir -p "${LOG_DIR}"

DRY_RUN=false
LOCAL_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            ;;
        --local-only)
            LOCAL_ONLY=true
            ;;
        --help|-h)
            echo "Usage: ./delete.sh [--dry-run] [--local-only]"
            echo ""
            echo "Options:"
            echo "  --dry-run     Show what would be deleted without deleting anything"
            echo "  --local-only  Only clean expired EC2 local backups (skip S3)"
            echo "  --help, -h    Display this help message"
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1 (see --help)"
            exit 1
            ;;
    esac
    shift
done

log() {
    local level="$1"
    shift
    local log_line
    log_line="[$(date '+%Y-%m-%d %H:%M:%S %Z')] [${level}] $*"
    echo -e "${log_line}"
    echo "${log_line}" >> "${LOG_FILE}"
}

log_info()  { log "INFO" "ℹ️  $*"; }
log_warn()  { log "WARN" "⚠️  $*"; }
log_error() { log "ERROR" "❌ $*"; }

# --- 1. EC2 Local Cleanup ---
prune_local() {
    local dir="$1"
    local max_minutes="$2"
    [[ -d "${dir}" ]] || return 0

    local old_file
    while IFS= read -r old_file; do
        [[ -z "${old_file}" ]] && continue
        if [[ "${DRY_RUN}" == "true" ]]; then
            log_info "[DRY-RUN] Would prune expired local snapshot: ${old_file}"
            continue
        fi
        rm -f "${old_file}"
        log_info "Pruned expired local snapshot: $(basename "${old_file}")"
    done < <(find "${dir}" -maxdepth 1 -type f -name "mano_db_snapshot_*.tar.gz" -mmin +"${max_minutes}" -print)
}

log_info "Applying local retention (hourly ${LOCAL_KEEP_HOURLY_HOURS}h, downloads/fallback ${LOCAL_KEEP_DAILY_DAYS} days, dry_run=${DRY_RUN})..."
prune_local "${BACKUP_DIR}/snapshots/hourly" $(( LOCAL_KEEP_HOURLY_HOURS * 60 ))
prune_local "${BACKUP_DIR}/snapshots" $(( LOCAL_KEEP_DAILY_DAYS * 24 * 60 ))
prune_local "${BACKUP_DIR}/downloads" $(( LOCAL_KEEP_DAILY_DAYS * 24 * 60 ))

# --- 2. S3 Cleanup ---
if [[ "${LOCAL_ONLY}" == "true" ]]; then
    exit 0
fi

if [[ "${S3_ENABLED}" != "true" ]]; then
    log_info "S3 is disabled (S3_ENABLED=${S3_ENABLED}); skipping S3 cleanup."
    exit 0
fi

if ! command -v aws >/dev/null 2>&1; then
    log_error "AWS CLI not found (PATH=${PATH})."
    exit 1
fi

if [[ -z "${S3_KEEP_DAILY_DAYS:-}" || -z "${S3_KEEP_WEEKLY_DAYS:-}" ]]; then
    log_warn "S3_KEEP_DAILY_DAYS or S3_KEEP_WEEKLY_DAYS not set in config/backup.conf; skipping S3 cleanup."
    exit 0
fi

AWS_ARGS=()
if [[ -n "${AWS_PROFILE}" ]]; then
    AWS_ARGS=(--profile "${AWS_PROFILE}")
fi

prune_s3_tier() {
    local s3_tier="$1"
    local keep_days="$2"

    if [[ ! "${keep_days}" =~ ^[0-9]+$ ]] || (( keep_days < 1 )); then
        log_error "Invalid S3 retention days for '${s3_tier}': ${keep_days} (must be >= 1)"
        return 1
    fi

    local list_prefix="s3://${S3_BUCKET}/${S3_PREFIX}/${s3_tier}/"
    local cutoff_epoch=$(( $(date +%s) - keep_days * 86400 ))
    local line key fname file_date file_epoch

    while IFS= read -r line; do
        key=$(awk '{print $4}' <<< "${line}")
        [[ -z "${key}" ]] && continue
        fname=$(basename "${key}")
        if [[ "${fname}" =~ ^mano_db_snapshot_([0-9]{4}-[0-9]{2}-[0-9]{2})_[0-9]{4}_[a-z]+\.tar\.gz$ ]]; then
            file_date="${BASH_REMATCH[1]}"
            file_epoch=$(date -d "${file_date} 00:00:00" +%s 2>/dev/null || echo "")
            if [[ -z "${file_epoch}" ]] || [[ "$(date -d "@${file_epoch}" +%F 2>/dev/null)" != "${file_date}" ]]; then
                log_warn "Invalid snapshot date in S3 filename: ${fname}"
                continue
            fi
            if (( file_epoch <= cutoff_epoch )); then
                if [[ "${DRY_RUN}" == "true" ]]; then
                    log_info "[DRY-RUN] Would prune expired S3 ${s3_tier} snapshot: ${fname}"
                    continue
                fi
                if aws ${AWS_ARGS[@]+"${AWS_ARGS[@]}"} s3 rm "${list_prefix}${fname}" --region "${S3_REGION}" --only-show-errors; then
                    log_info "Pruned expired S3 ${s3_tier} snapshot: ${fname}"
                else
                    log_warn "Failed to prune expired S3 ${s3_tier} snapshot: ${fname}"
                fi
            fi
        fi
    done < <(aws ${AWS_ARGS[@]+"${AWS_ARGS[@]}"} s3 ls "${list_prefix}" --region "${S3_REGION}" 2>/dev/null || true)
}

log_info "Applying S3 retention (daily ${S3_KEEP_DAILY_DAYS} days, weekly ${S3_KEEP_WEEKLY_DAYS} days, dry_run=${DRY_RUN})..."
prune_s3_tier "daily" "${S3_KEEP_DAILY_DAYS}"
prune_s3_tier "weekly" "${S3_KEEP_WEEKLY_DAYS}"
