#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Common utilities for TimescaleDB to PostgreSQL migration

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Log file location (persistent in StatefulSet)
LOG_DIR="${MIGRATION_WORK_DIR:-/migration-data}/logs"
mkdir -p "${LOG_DIR}"
CURRENT_LOG_FILE="${LOG_DIR}/migration_$(date +%Y%m%d_%H%M%S).log"
MASTER_LOG_FILE="${LOG_DIR}/migration_master.log"

# Logging functions that write to both console and file
log_info() {
    local msg="[INFO] $(date '+%Y-%m-%d %H:%M:%S') - $1"
    echo "${msg}"
    echo "${msg}" >> "${CURRENT_LOG_FILE}"
    echo "${msg}" >> "${MASTER_LOG_FILE}"
}

log_success() {
    local msg="[SUCCESS] $(date '+%Y-%m-%d %H:%M:%S') - $1"
    echo -e "${GREEN}${msg}${NC}"
    echo "${msg}" >> "${CURRENT_LOG_FILE}"
    echo "${msg}" >> "${MASTER_LOG_FILE}"
}

log_warning() {
    local msg="[WARNING] $(date '+%Y-%m-%d %H:%M:%S') - $1"
    echo -e "${YELLOW}${msg}${NC}"
    echo "${msg}" >> "${CURRENT_LOG_FILE}"
    echo "${msg}" >> "${MASTER_LOG_FILE}"
}

log_error() {
    local msg="[ERROR] $(date '+%Y-%m-%d %H:%M:%S') - $1"
    echo -e "${RED}${msg}${NC}"
    echo "${msg}" >> "${CURRENT_LOG_FILE}"
    echo "${msg}" >> "${MASTER_LOG_FILE}"
}

# Parse JDBC URI to extract connection details
# Format: jdbc:postgresql://host:port/database?params
parse_jdbc_uri() {
    local uri=$1
    local var_prefix=$2
    
    # Remove jdbc:postgresql:// prefix
    local connection_string="${uri#jdbc:postgresql://}"
    
    # Extract username and password from URI if present (format: user:pass@host:port/db)
    local userpass=""
    local hostportdb=""
    if [[ $connection_string == *@* ]]; then
        userpass="${connection_string%%@*}"
        hostportdb="${connection_string#*@}"
    else
        hostportdb="$connection_string"
    fi
    
    # Extract username and password if present
    if [ -n "$userpass" ]; then
        local user="${userpass%%:*}"
        local pass="${userpass#*:}"
        export "${var_prefix}_USER"="$user"
        export "${var_prefix}_PASSWORD"="$pass"
    fi
    
    # Remove query parameters if present
    hostportdb="${hostportdb%%\?*}"
    log_info "hostportdb: $hostportdb"
    
    # Extract host, port, and database
    local hostport="${hostportdb%%/*}"
    log_info "hostport: $hostport"
    local database="${hostportdb#*/}"
    
    # Extract host and port
    local host="${hostport%%:*}"
    local port="${hostport#*:}"
    log_info "host: $host"
    log_info "port: $port"
    # If port is same as host, use default port
    if [ "$port" = "$host" ]; then
        port="5432"
    fi
    
    export "${var_prefix}_HOST"="$host"
    export "${var_prefix}_PORT"="$port"
    # export "${var_prefix}_DATABASE"="$database"
}

# Load environment variables with defaults
load_env() {
    # Parse TimescaleDB URI if provided (from statefulset.yaml)
    if [ -n "${TIMESCALEDB_URI:-}" ]; then
        log_info "Parsing TIMESCALEDB_URI from environment"
        parse_jdbc_uri "$TIMESCALEDB_URI" "TSDB"
    fi
    
    # Parse Secondary TimescaleDB URI if provided (from statefulset.yaml)
    if [ -n "${SECONDARY_TIMESCALEDB_URI:-}" ]; then
        log_info "Parsing SECONDARY_TIMESCALEDB_URI from environment"
        parse_jdbc_uri "$SECONDARY_TIMESCALEDB_URI" "SECONDARY_TSDB"
    fi
    
    # Parse PostgreSQL URI if provided (from statefulset.yaml)
    if [ -n "${POSTGRESDB_URI:-}" ]; then
        log_info "Parsing POSTGRESDB_URI from environment"
        parse_jdbc_uri "$POSTGRESDB_URI" "POSTGRES"
    fi
    
    # Override with explicit username/password from statefulset if provided
    if [ -n "${POSTGRES_USERNAME:-}" ]; then
        export POSTGRES_USER="${POSTGRES_USERNAME}"
    fi
    if [ -n "${POSTGRES_PASSWORD:-}" ]; then
        export POSTGRES_PASSWORD="${POSTGRES_PASSWORD}"
    fi
    
    # Source TSDB Configuration (with fallback defaults)
    export TSDB_URI="${TIMESCALEDB_URI:-}"
    export TSDB_HOST="${TSDB_HOST:-timescaledb-single-chart}"
    export TSDB_PORT="${TSDB_PORT:-5432}"
    export SECONDARY_TSDB_URI="${SECONDARY_TIMESCALEDB_URI:-}"
    export SECONDARY_TSDB_HOST="${SECONDARY_TSDB_HOST:-timescaledb-single-chart-replica}"
    export SECONDARY_TSDB_PORT="${SECONDARY_TSDB_PORT:-5432}"
    export TSDB_DATABASE="${TSDB_DATABASE:-postgres}"
    export TSDB_USER="${TIMESCALEDB_USERNAME:-postgres}"
    export TSDB_PASSWORD="${TIMESCALEDB_PASSWORD:-}"
    export TSDB_INSTALLED="${TIMESCALEDB_INSTALLED:-true}"
    export TSDB_SECRET_NAME="${TSDB_SECRET_NAME:-harness-secrets}"
    export TSDB_SECRET_PASSWORD_KEY="${TSDB_SECRET_PASSWORD_KEY:-timescaledbPostgresPassword}"
    export TSDB_SECRET_USER_KEY="${TSDB_SECRET_USER_KEY:-timescaledbPostgresUsername}"
    export TSDB_SSL_ENABLED="${TSDB_SSL_ENABLED:-false}"

    # Target PostgreSQL Configuration (with fallback defaults)
    export POSTGRES_URI="${POSTGRESDB_URI:-}"
    export POSTGRES_HOST="${POSTGRES_HOST:-postgres}"
    export POSTGRES_PORT="${POSTGRES_PORT:-5432}"
    export POSTGRES_DATABASE="${POSTGRES_DATABASE:-postgres}"
    export POSTGRES_USER="${POSTGRES_USERNAME:-postgres}"
    export POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"
    export POSTGRES_INSTALLED="${POSTGRES_INSTALLED:-true}"
    export POSTGRES_SECRET_NAME="${POSTGRES_SECRET_NAME:-postgres}"
    export POSTGRES_SECRET_PASSWORD_KEY="${POSTGRES_SECRET_PASSWORD_KEY:-postgres-password}"
    export POSTGRES_SECRET_USER_KEY="${POSTGRES_SECRET_USER_KEY:-username}"
    export POSTGRES_SSLMODE="${POSTGRES_SSLMODE:-disable}"
    
    # Derive POSTGRES_SSL_ENABLED from POSTGRES_SSLMODE for backward compatibility
    if [ "${POSTGRES_SSLMODE}" = "require" ]; then
        export POSTGRES_SSL_ENABLED="true"
    else
        export POSTGRES_SSL_ENABLED="false"
    fi

    # Migration Configuration
    export MIGRATION_ENABLED="${MIGRATION_ENABLED:-true}"
    export MIGRATION_COMPLETE="${MIGRATION_COMPLETE:-false}"
    export MIGRATION_COMPLETED_AT="${MIGRATION_COMPLETED_AT:-}"
    export UPGRADE_TIME="${UPGRADE_TIME:-}"
    export WAIT_TIME="${WAIT_TIME:-1440}"
    export MIGRATION_WORK_DIR="${MIGRATION_WORK_DIR:-/migration-data}"
    export MIGRATION_STATUS_FILE="${MIGRATION_STATUS_FILE:-${MIGRATION_WORK_DIR}/migration-status.json}"
    export DUMP_FILE_PREFIX="${DUMP_FILE_PREFIX:-tsdb_dump}"
    export DUMP_FORMAT="${DUMP_FORMAT:-directory}"  # directory format for parallel restore
    export TIMESTAMP_FILE="${TIMESTAMP_FILE:-${MIGRATION_WORK_DIR}/last_dump_timestamp.txt}"
    export LAST_DUMP_FILE="${LAST_DUMP_FILE:-${MIGRATION_WORK_DIR}/last_dump_file.txt}"
    export SCRIPT_DURATION_FILE="${SCRIPT_DURATION_FILE:-${MIGRATION_WORK_DIR}/script_duration.txt}"
    export HYPERTABLES_LIST_DIR="${HYPERTABLES_LIST_DIR:-${MIGRATION_WORK_DIR}/hypertables}"
    export PARTITION_COMMANDS_DIR="${PARTITION_COMMANDS_DIR:-${MIGRATION_WORK_DIR}/partition_commands}"
    export INCREMENTAL_SYNC_DIR="${INCREMENTAL_SYNC_DIR:-${MIGRATION_WORK_DIR}/incremental_sync}"
    export FULL_COPY_FAILED_FILE="${FULL_COPY_FAILED_FILE:-${INCREMENTAL_SYNC_DIR}/full_copy_failed_tables.txt}"
    export MAX_PARALLEL_JOBS="${MAX_PARALLEL_JOBS:-4}"
    export LOG_LEVEL="${LOG_LEVEL:-INFO}"

    # Retry Configuration
    export MAX_RETRIES="${MAX_RETRIES:-3}"
    export RETRY_DELAY_SECONDS="${RETRY_DELAY_SECONDS:-30}"

    # Performance
    export DUMP_COMPRESSION_METHOD="${DUMP_COMPRESSION_METHOD:-zstd}"
    export DUMP_COMPRESSION_LEVEL="${DUMP_COMPRESSION_LEVEL:-7}"
    export RESTORE_PARALLEL_WORKERS="${RESTORE_PARALLEL_WORKERS:-8}"

    # Feature Flags
    export DRY_RUN="${DRY_RUN:-false}"
    export BACKUP_BEFORE_RESTORE="${BACKUP_BEFORE_RESTORE:-true}"
    export REVERT_UPDATE_ENDPOINT="${REVERT_UPDATE_ENDPOINT:-false}"
    export SKIP_PRE_MIGRATION_CHECKS="${SKIP_PRE_MIGRATION_CHECKS:-false}"
    export SKIP_SCHEMA_EXTRACT="${SKIP_SCHEMA_EXTRACT:-false}"
    export SKIP_FUNCTION_RECREATION="${SKIP_FUNCTION_RECREATION:-false}"
    export SKIP_HYPERTABLE_RECREATION="${SKIP_HYPERTABLE_RECREATION:-false}"
    export SKIP_CRONJOB_CREATION="${SKIP_CRONJOB_CREATION:-false}"
    export SKIP_DUMP="${SKIP_DUMP:-false}"
    export SKIP_RESTORE="${SKIP_RESTORE:-false}"
    export SKIP_HYPER_TABLE_MIGRATION="${SKIP_HYPER_TABLE_MIGRATION:-false}"
    export SKIP_VALIDATION="${SKIP_VALIDATION:-false}"
    export SKIP_ENDPOINT_UPDATE="${SKIP_ENDPOINT_UPDATE:-false}"
    export SKIP_INCREMENTAL_SYNC="${SKIP_INCREMENTAL_SYNC:-false}"
    export SKIP_CUTOVER_FULL_COPY="${SKIP_CUTOVER_FULL_COPY:-false}"
    export TSDB_SCALE_DOWN="${TSDB_SCALE_DOWN:-false}"
    export MIGRATOR_SCALE_DOWN="${MIGRATOR_SCALE_DOWN:-true}"
}

# Validate required environment variables
validate_env() {
    local missing_vars=()
    
    # Check if we have TimescaleDB connection info (either URI or individual vars)
    if [ -z "${TIMESCALEDB_URI:-}" ]; then
        # If no URI, check individual variables
        if [ -z "${TSDB_HOST:-}" ]; then
            missing_vars+=("TSDB_HOST or TIMESCALEDB_URI")
        fi
        if [ -z "${TSDB_PASSWORD:-}" ]; then
            missing_vars+=("TSDB_PASSWORD")
        fi
    fi
    
    # Check if we have PostgreSQL connection info (either URI or individual vars)
    if [ -z "${POSTGRESDB_URI:-}" ]; then
        # If no URI, check individual variables
        if [ -z "${POSTGRES_HOST:-}" ]; then
            missing_vars+=("POSTGRES_HOST or POSTGRESDB_URI")
        fi
        if [ -z "${POSTGRES_PASSWORD:-}" ]; then
            missing_vars+=("POSTGRES_PASSWORD")
        fi
    fi
    
    # Always require work directory
    if [ -z "${MIGRATION_WORK_DIR:-}" ]; then
        missing_vars+=("MIGRATION_WORK_DIR")
    fi

    if [ ${#missing_vars[@]} -gt 0 ]; then
        log_error "Missing required environment variables: ${missing_vars[*]}"
        log_error "Please provide either:"
        log_error "  - TIMESCALEDB_URI and POSTGRESDB_URI (with POSTGRES_USERNAME/POSTGRES_PASSWORD)"
        log_error "  - Or individual connection variables (TSDB_HOST, POSTGRES_HOST, etc.)"
        return 1
    fi

    log_success "Environment validation passed"
    log_info "Configuration:"
    log_info "  TimescaleDB: ${TSDB_HOST}:${TSDB_PORT}/${TSDB_DATABASE}"
    log_info "  PostgreSQL: ${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DATABASE}"
}

# Create PostgreSQL connection string
get_tsdb_connstr() {
    echo "postgresql://${TSDB_USER}:${TSDB_PASSWORD}@${TSDB_HOST}:${TSDB_PORT}/${TSDB_DATABASE}"
}

get_postgres_connstr() {
    local connstr="postgresql://${POSTGRES_USER}:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DATABASE}"
    if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
        connstr="${connstr}?sslmode=require"
    fi
    echo "${connstr}"
}

# Retry logic wrapper
retry_command() {
    local max_attempts=$1
    shift
    local cmd="$@"
    local attempt=1

    while [ $attempt -le $max_attempts ]; do
        log_info "Attempt $attempt of $max_attempts: $cmd"
        if eval "$cmd"; then
            log_success "Command succeeded on attempt $attempt"
            return 0
        else
            log_warning "Command failed on attempt $attempt"
            if [ $attempt -lt $max_attempts ]; then
                log_info "Waiting ${RETRY_DELAY_SECONDS} seconds before retry..."
                sleep "${RETRY_DELAY_SECONDS}"
            fi
            attempt=$((attempt + 1))
        fi
    done

    log_error "Command failed after $max_attempts attempts"
    return 1
}

# Helper function to set PGSSLMODE based on host
set_pgsslmode_for_host() {
    local host=$1
    
    if [ "${host}" = "${POSTGRES_HOST}" ]; then
        # Connecting to PostgreSQL
        if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
            export PGSSLMODE="require"
        else
            export PGSSLMODE="disable"
        fi
    elif [ "${host}" = "${TSDB_HOST}" ] || [ "${host}" = "${SECONDARY_TSDB_HOST}" ]; then
        # Connecting to TimescaleDB
        if [ "${TSDB_SSL_ENABLED}" = "true" ]; then
            export PGSSLMODE="require"
        else
            export PGSSLMODE="disable"
        fi
    else
        # Unknown host - default to disable for safety
        export PGSSLMODE="disable"
    fi
}

# Test database connectivity
test_connection() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local label=$6
    local max_retries=5

    log_info "Testing connection to ${label}..."

    export PGPASSWORD="${password}"
    # Set SSL mode based on which database we're connecting to
    set_pgsslmode_for_host "${host}"
    log_info "Using SSL mode: ${PGSSLMODE}"

    retry_command "${max_retries}" \
        "psql -h \"${host}\" -p \"${port}\" -U \"${user}\" -d \"${database}\" -c \"SELECT 1;\" > /dev/null 2>&1"

    if [ $? -eq 0 ]; then
        log_success "Successfully connected to ${label}"
        return 0
    else
        log_error "Failed to connect to ${label}"
        return 1
    fi
}

# Get list of all TSDBdatabases
get_db_list() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local label=$6

    log_info "Getting list of databases from ${label}..."

    local result

    # Run execute_sql but do not let a failure abort the script
    if ! result=$(execute_sql "$host" "$port" "$database" "$user" "$password" \
      "SELECT datname FROM pg_database
       WHERE datistemplate = false
         AND datname NOT IN ('postgres', 'template0', 'template1')
       ORDER BY datname;" 2>/dev/null); then
        result=""
    fi

    result=$(printf '%s\n' "$result" \
           | sed -E 's/^[[:space:]]+|[[:space:]]+$//g' \
           | grep -vE '^(datname|[-]+)$' \
           | awk '{print $1}' \
           | tr '\n' ' ' \
           | sed -E 's/[[:space:]]+$//')

    if [ -z "$result" ]; then
        log_warning "No databases found, using current database only: ${database}"
        result="${database}"
    fi

    log_info "Databases to scan: ${result}"
    printf '%s' "$result"
}

# Check disk space
check_disk_space() {
    pvc_name=$1
    ns=$2
    required_gb=$3

    if pvc_cap=$(kubectl get pvc "${pvc_name}" -n "${ns}" -o jsonpath='{.status.capacity.storage}' 2>/dev/null); then
        log_info "PVC reports capacity: ${pvc_cap}"
        log_info "Required space: ${required_gb}GB"

        pvc_cap_num=$(echo "${pvc_cap}" | sed 's/[^0-9]//g')
        if [ "${pvc_cap_num}" -ge "${required_gb}" ]; then
            log_success "Sufficient disk space available"
            return 0
        else
            log_error "Insufficient disk space. Available: ${pvc_cap}, Required: ${required_gb}GB"
            return 1
        fi
    else
        log_error "Failed to get PVC capacity. Please check permissions / storageclass and try again."
        return 1
    fi
}

wait_for_pvc_expansion() {
    pvc_name=$1
    ns=$2
    required_gb=$3

    # Wait loop for expansion (check disk space)
    MAX_WAIT_SECONDS=$((10 * 60))  # 10 minutes
    SLEEP_INTERVAL=30
    ELAPSED=0

    while [ $ELAPSED -lt $MAX_WAIT_SECONDS ]; do
        if check_disk_space "${pvc_name}" "${ns}" "${required_gb}"; then
            log_success "Volume expansion completed! Continuing with dump..."
            return 0
        fi

        log_info "Still insufficient disk space. Rechecking in ${SLEEP_INTERVAL}s..."
        sleep "${SLEEP_INTERVAL}"
        ELAPSED=$((ELAPSED + SLEEP_INTERVAL))
    done

    # Final verification
    if ! check_disk_space "${pvc_name}" "${ns}" "${required_gb}"; then
        log_error "PVC did not expand within ${MAX_WAIT_SECONDS}s. Please verify storageclass allows expansion or resize the PVC manually."
        exit 1
    fi
}

# Update (remove previous entry for $db and append new "db path" line)
update_last_dump_file() {
    local db="$1"
    local path="$2"
    local last_dump_file="$3"
    local tmp

    touch "$last_dump_file"

    tmp=$(mktemp) || { echo "mktemp failed" >&2; return 1; }

    # Keep all lines whose first field != db, then append the new entry
    awk -v db="$db" -v path="$path" '$1 != db { print } END { print db, path }' "$last_dump_file" > "$tmp" \
        && mv "$tmp" "$last_dump_file"
}

# Get dump location for a given db (prints path or nothing if not found)
get_dump_location_for_db() {
    local db="$1"
    local last_dump_file="$2"

    awk -v db="$db" '$1 == db { $1=""; sub(/^ +/,""); print; exit }' "$last_dump_file"
}

update_db_dump_timestamp() {
    local db="$1"
    local timestamp="$2"
    local last_dump_timestamp_file="$3"

    touch "$last_dump_timestamp_file" || { echo "touch failed" >&2; return 1; }

    # If db already exists, do nothing (keep original timestamp)
    if grep -q "^${db} " "$last_dump_timestamp_file" 2>/dev/null; then
        return 0
    fi

    printf '%s %s\n' "$db" "$timestamp" >> "$last_dump_timestamp_file" || {
        echo "append failed" >&2
        return 1
    }

    return 0
}

# Get dump timestamp for a given db (prints timestamp or nothing if not found)
get_db_dump_timestamp() {
    local db="$1"
    local last_dump_timestamp_file="$2"

    awk -v db="$db" '$1 == db { $1=""; sub(/^ +/,""); print; exit }' "$last_dump_timestamp_file"
}

# Get dump size in KB
get_dump_size_kb() {
    local path="$1"
    local size_kb
    local size_bytes

    if [ -d "${path}" ]; then
        # Directory → size in KB
        size_kb=$(du -sk "${path}" | cut -f1)
    else
        # File → get bytes using ls
        size_bytes=$(ls -l "${path}" | awk '{print $5}')
        size_kb=$((size_bytes / 1024))
    fi

    echo "${size_kb}"
}

convert_interval_to_period() {
    local interval_microseconds=$1
    
    # Convert microseconds to days
    local interval_days=$(awk "BEGIN {printf \"%.0f\", (${interval_microseconds}/86400000000)}")
    
    # Try to convert to months (assume 30 days per month)
    local months=$((interval_days / 30))
    local remainder=$((interval_days % 30))
    
    if [ $remainder -eq 0 ] && [ $months -gt 0 ]; then
        # Evenly divisible by 30, return months
        echo "${months} months"
    else
        # Not evenly divisible, return days
        echo "${interval_days} days"
    fi
}

# Update migration status
update_migration_status() {
    local step=$1
    local status=$2
    local message=$3

    local timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    
    mkdir -p "$(dirname "${MIGRATION_STATUS_FILE}")"
    
    # Create or update status file
    if [ -f "${MIGRATION_STATUS_FILE}" ]; then
        # Read existing status
        local existing=$(cat "${MIGRATION_STATUS_FILE}")
    else
        # Initialize new status file
        echo '{"steps":[]}' > "${MIGRATION_STATUS_FILE}"
    fi

    # Update status using jq if available, otherwise simple append
    if command -v jq &> /dev/null; then
        local temp_file=$(mktemp)
        jq --arg step "$step" \
           --arg status "$status" \
           --arg message "$message" \
           --arg timestamp "$timestamp" \
           '.steps += [{"step": $step, "status": $status, "message": $message, "timestamp": $timestamp}] | .last_updated = $timestamp' \
           "${MIGRATION_STATUS_FILE}" > "$temp_file"
        mv "$temp_file" "${MIGRATION_STATUS_FILE}"
    else
        # Fallback: simple append
        echo "{\"step\": \"$step\", \"status\": \"$status\", \"message\": \"$message\", \"timestamp\": \"$timestamp\"}" >> "${MIGRATION_STATUS_FILE}.log"
    fi

    log_info "Migration status updated: ${step} - ${status}"
}

# Get table size in MB
get_table_size() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local table=$6

    export PGPASSWORD="${password}"
    # Set SSL mode based on host
    set_pgsslmode_for_host "${host}"
    psql -h "${host}" -p "${port}" -U "${user}" -d "${database}" -t -c \
        "SELECT pg_size_pretty(pg_total_relation_size('${table}'));" | xargs
}

# Get row count
get_row_count() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local table=$6

    export PGPASSWORD="${password}"
    # Set SSL mode based on host
    set_pgsslmode_for_host "${host}"
    psql -h "${host}" -p "${port}" -U "${user}" -d "${database}" -t -c \
        "SELECT COUNT(*) FROM ${table};" | xargs
}

check_migration_step_status() {
    local step_name=$1
    local status=$2
    
    if [ ! -f "${MIGRATION_STATUS_FILE}" ]; then
        return 1
    fi

    local found=$(jq -r --arg step "$step_name" --arg status "$status" \
        '.steps[] | select(.step == $step and .status == $status) | .step' \
        "${MIGRATION_STATUS_FILE}" 2>/dev/null | head -1)
    
    if [ -n "$found" ]; then
        return 0
    else
        return 1
    fi
}

# Mark migration as completed
mark_migration_completed() {
    local completed_at=$(get_timestamp)
    local migrator_cm="tsdb-to-psql-migrator"
    local namespace=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace)
    
    update_migration_status "MIGRATION_COMPLETED" "true" "Migration completed at ${completed_at}"
    
    # Update both keys in the configmap
    kubectl patch configmap "${migrator_cm}" -n "${namespace}" --type='json' -p='[
        {"op":"replace","path":"/data/MIGRATION_COMPLETE","value":"true"},
        {"op":"replace","path":"/data/MIGRATION_COMPLETED_AT","value":"'"${completed_at}"'"}
    ]'

    log_success "Migration marked as completed at ${completed_at}"
}

# Check if migration is completed
is_migration_completed() {
    log_info "Checking Migration Status..."
    
    if [ "${MIGRATION_COMPLETE}" = "true" ]; then
        log_success "Migration has been already completed!!!"
        return 0
    fi
    return 1
}

# Execute SQL file
execute_sql_file() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local sql_file=$6

    log_info "Executing SQL file: ${sql_file}"
    export PGPASSWORD="${password}"
    # Set SSL mode based on host
    set_pgsslmode_for_host "${host}"
    
    psql -h "${host}" -p "${port}" -U "${user}" -d "${database}" -A -t -f "${sql_file}"
}

# Execute SQL query for DDL
execute_sql_verbose() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local query=$6

    export PGPASSWORD="${password}"
    # Set SSL mode based on host
    set_pgsslmode_for_host "${host}"
    psql -h "${host}" -p "${port}" -U "${user}" -d "${database}" -c "${query}"
}

# Execute SQL query
execute_sql() {
    local host=$1
    local port=$2
    local database=$3
    local user=$4
    local password=$5
    local query=$6

    export PGPASSWORD="${password}"
    # Set SSL mode based on host
    set_pgsslmode_for_host "${host}"
    psql -h "${host}" -p "${port}" -U "${user}" -d "${database}" -A -t -c "${query}"
}

get_timestamp(){
    date -u +"%Y-%m-%dT%H:%M:%SZ"
}

# Function to calculate duration
calculate_duration() {
    local start=$1
    local end=$2
    
    # Convert ISO 8601 timestamps to Unix epoch seconds
    local start_epoch=$(date -d "$start" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "$start" +%s 2>/dev/null)
    local end_epoch=$(date -d "$end" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "$end" +%s 2>/dev/null)
    
    # Calculate duration in seconds
    local duration=$(( end_epoch - start_epoch ))
    
    # Convert seconds into HH:MM:SS
    local hours=$(( duration / 3600 ))
    local minutes=$(( (duration % 3600) / 60 ))
    local seconds=$(( duration % 60 ))
    
    log_info "Total time taken: $(printf "%02d:%02d:%02d" $hours $minutes $seconds)"
}

# Initialize
load_env

log_info "Common utilities loaded successfully"
