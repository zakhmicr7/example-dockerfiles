#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Dump data from TimescaleDB
# Performs pg_dump with appropriate options for large datasets

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "update_endpoint" "completed"; then
    log_info "TimescaleDB endpoint has already been updated for services."
    log_info "This step is expected to be run before endpoint update step."
    exit 0
fi

DBLIST=${DBLIST:-}
log_info "Doing data dump for databases: $DBLIST"

log_info "Starting data dump from TimescaleDB..."

# Test connection
test_connection "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB"

# Check disk space (estimate 30% of DB size for dump)
log_info "Checking disk space for dump..."

DB_SIZE_BYTES=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "select SUM(pg_database_size(datname)) from pg_database;" | tail -1 | tr -d '[:space:]')
DB_SIZE_GB=$((DB_SIZE_BYTES / 1024 / 1024 / 1024))
REQUIRED_SPACE_GB=$((DB_SIZE_GB / 100 * 30  + 10))  # Add 10GB buffer

log_info "Database size: ${DB_SIZE_GB}GB, Required space: ${REQUIRED_SPACE_GB}GB"

# Get current namespace dynamically
CURRENT_NS=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace)
if [ -z "$CURRENT_NS" ]; then
    CURRENT_NS="default"
fi

log_info "Current namespace: ${CURRENT_NS}"

for DB in $DBLIST; do
    # Record current timestamp for incremental sync
    CURRENT_TIMESTAMP=$(get_timestamp)
    update_db_dump_timestamp "${DB}" "${CURRENT_TIMESTAMP}" "${TIMESTAMP_FILE}"
    log_info "Dump timestamp recorded for database ${DB}: ${CURRENT_TIMESTAMP}"

    START_TIME_PER_DB=$(get_timestamp)
    log_info "Data dump process started at ${START_TIME_PER_DB} for database: ${DB}" | tee -a "${SCRIPT_DURATION_FILE}"

    log_info "Dumping database: $DB"
    export PGPASSWORD="${TSDB_PASSWORD}"
    
    # Set SSL mode for TimescaleDB connection
    set_pgsslmode_for_host "${TSDB_HOST}"
    
    if [ "$DUMP_FORMAT" = "directory" ]; then
        log_info "Dumping data in directory format (supports parallel restore)..."
        # Create dump directory for each database
        DB_DUMP_LOCATION="${MIGRATION_WORK_DIR}/${DUMP_FILE_PREFIX}/${DB}/${DUMP_FILE_PREFIX}_$(date +%Y%m%d_%H%M%S)"
        mkdir -p "${DB_DUMP_LOCATION}"
    
        # Perform dump for each database
        retry_command "${MAX_RETRIES}" \
            "pg_dump -h ${TSDB_HOST} \
                     -p ${TSDB_PORT} \
                     -U ${TSDB_USER} \
                     -d ${DB} \
                     -Fd \
                     -Z ${DUMP_COMPRESSION_LEVEL} \
                     -j ${MAX_PARALLEL_JOBS} \
                     -f ${DB_DUMP_LOCATION} \
                     --exclude-schema=_timescaledb_* \
                     --data-only \
                     --column-inserts \
                     --on-conflict-do-nothing \
                     --verbose \
                     --no-owner \
                     --disable-triggers \
                     --no-privileges"
    
    elif [ "$DUMP_FORMAT" = "custom" ]; then
        log_info "Dumping data in custom format..."
        # Create dump directory for each database
        DB_DUMP_LOCATION="${MIGRATION_WORK_DIR}/${DUMP_FILE_PREFIX}/${DB}/${DUMP_FILE_PREFIX}_$(date +%Y%m%d_%H%M%S).dump"
        mkdir -p "${DB_DUMP_LOCATION}"
    
        # Perform dump for each database
        retry_command "${MAX_RETRIES}" \
            "pg_dump -h ${TSDB_HOST} \
                     -p ${TSDB_PORT} \
                     -U ${TSDB_USER} \
                     -d ${DB} \
                     -Fc \
                     -Z ${DUMP_COMPRESSION_LEVEL} \
                     -j ${MAX_PARALLEL_JOBS} \
                     -f ${DB_DUMP_LOCATION} \
                     --exclude-schema=_timescaledb_* \
                     --data-only \
                     --column-inserts \
                     --on-conflict-do-nothing \
                     --verbose \
                     --no-owner \
                     --disable-triggers \
                     --no-privileges"
    
    else
        log_info "Dumping data in plain SQL format..."
        # Create dump directory for each database
        DB_DUMP_LOCATION="${MIGRATION_WORK_DIR}/${DUMP_FILE_PREFIX}/${DB}/${DUMP_FILE_PREFIX}_$(date +%Y%m%d_%H%M%S).sql"
        mkdir -p "${DB_DUMP_LOCATION}"
    
        # Perform dump for each database
        retry_command "${MAX_RETRIES}" \
            "pg_dump -h ${TSDB_HOST} \
                     -p ${TSDB_PORT} \
                     -U ${TSDB_USER} \
                     -d ${DB} \
                     -f ${DB_DUMP_LOCATION} \
                     --exclude-schema=_timescaledb_* \
                     --data-only \
                     --column-inserts \
                     --on-conflict-do-nothing \
                     --verbose \
                     --no-owner \
                     --disable-triggers \
                     --no-privileges"
    fi

    if [ $? -eq 0 ]; then
        END_TIME_PER_DB=$(get_timestamp)
        log_success "Data dump completed successfully at ${END_TIME_PER_DB} for DATABASE: ${DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
    
        # Calculate dump size
        DUMP_SIZE=$(get_dump_size_kb "${DB_DUMP_LOCATION}")
        log_info "Dump size: ${DUMP_SIZE} KB" | tee -a "${SCRIPT_DURATION_FILE}"
        log_info "Dump location: ${DB_DUMP_LOCATION}" | tee -a "${SCRIPT_DURATION_FILE}"
    
        # Update last dump file path for db to restore
        update_last_dump_file "${DB}" "${DB_DUMP_LOCATION}" "${LAST_DUMP_FILE}"
    
        # Update migration status
        update_migration_status "dump_data" "completed" "Data dump completed successfully for DATABASE ${DB}: ${DUMP_SIZE}"
    else
        log_error "Data dump failed"
        update_migration_status "dump_data" "failed" "Data dump failed for DATABASE ${DB}"
        exit 1
    fi

    # Create checksum for verification
    log_info "Creating checksum for dump verification..."
    if [ -d "${DB_DUMP_LOCATION}" ]; then
        find "${DB_DUMP_LOCATION}" -type f -exec md5sum {} \; > "${DB_DUMP_LOCATION}.md5"
    else
        md5sum "${DB_DUMP_LOCATION}" > "${DB_DUMP_LOCATION}.md5"
    fi

    log_success "Data dump process completed successfully for DATABASE: ${DB}!"
done

log_success "Data dump process completed successfully!"
exit 0
