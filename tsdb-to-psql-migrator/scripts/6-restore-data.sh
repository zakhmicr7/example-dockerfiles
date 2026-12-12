#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Restore data to PostgreSQL
# Performs pg_restore with validation and error handling

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "update_endpoint" "completed"; then
    log_info "TimescaleDB endpoint has already been updated for services."
    log_info "This step is expected to be run before endpoint update step."
    exit 0
fi

DBLIST=${DBLIST:-}
log_info "Doing data restore for databases: $DBLIST"

# Test connection
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

# Check disk space on PostgreSQL server
log_info "Checking disk space on PostgreSQL server..."

POSTGRES_TABLESPACE=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "SELECT setting FROM pg_settings WHERE name = 'data_directory';")
log_info "PostgreSQL tablespace: ${POSTGRES_TABLESPACE}"

log_info "Verifying dump files..."
for DB in $DBLIST; do
    #  Get the last dump file path
    DB_DUMP_LOCATION=$(get_dump_location_for_db "${DB}" "${LAST_DUMP_FILE}")

    if [ -z "${DB_DUMP_LOCATION}" ] || [ ! -e "${DB_DUMP_LOCATION}" ]; then
        log_error "Dump file not found. Please run dump-data.sh first."
        exit 1
    fi

    log_info "Starting data restore to PostgreSQL..."
    log_info "Dump location: ${DB_DUMP_LOCATION}"

    # Get dump size
    DUMP_SIZE_KB=$(get_dump_size_kb "${DB_DUMP_LOCATION}")
    DUMP_SIZE_GB=$((DUMP_SIZE_KB / 1024 / 1024))
    REQUIRED_SPACE_GB=$((DUMP_SIZE_GB * 2 + 20))  # 2x dump size + 20GB buffer

    log_info "Dump size: ${DUMP_SIZE_GB}GB, Required space: ${REQUIRED_SPACE_GB}GB"

    # Verify checksum if available
    if [ -f "${DB_DUMP_LOCATION}.md5" ]; then
        log_info "Verifying dump checksum..."
        if [ -d "${DB_DUMP_LOCATION}" ]; then
            cd "${DB_DUMP_LOCATION}" && md5sum -c "${DB_DUMP_LOCATION}.md5"
        else
            md5sum -c "${DB_DUMP_LOCATION}.md5"
        fi
        
        if [ $? -eq 0 ]; then
            log_success "Checksum verification passed"
        else
            log_error "Checksum verification failed - dump may be corrupted"
            exit 1
        fi
    fi

    # Backup current database state (optional but recommended)
    if [ "${BACKUP_BEFORE_RESTORE}" = "true" ]; then
        log_info "Creating backup of current PostgreSQL state..."
        BACKUP_DIR="${MIGRATION_WORK_DIR}/postgres_backup/${DB}/postgres_backup_$(date +%Y%m%d_%H%M%S)"
        mkdir -p "${BACKUP_DIR}"
    
        export PGPASSWORD="${POSTGRES_PASSWORD}"
        # Set SSL mode for PostgreSQL connection
        set_pgsslmode_for_host "${POSTGRES_HOST}"
        pg_dump -h "${POSTGRES_HOST}" \
            -p "${POSTGRES_PORT}" \
            -U "${POSTGRES_USER}" \
            -d "${DB}" \
            -Fd \
            -Z ${DUMP_COMPRESSION_LEVEL} \
            -j ${MAX_PARALLEL_JOBS} \
            -f "${BACKUP_DIR}"
    
        if [ $? -eq 0 ]; then
            log_success "Backup created for database ${DB}: ${BACKUP_DIR}"
        else
            log_warning "Backup failed for database ${DB} - continuing with restore"
            rm -rf "${BACKUP_DIR}"
        fi
    fi
done

# Prepare PostgreSQL for large data load
log_info "Optimizing PostgreSQL for bulk load..."

# Temporarily adjust PostgreSQL settings for faster restore
export PGPASSWORD="${POSTGRES_PASSWORD}"
# Set SSL mode for PostgreSQL connection
set_pgsslmode_for_host "${POSTGRES_HOST}"
psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" <<EOF
-- Disable autovacuum during restore
ALTER SYSTEM SET autovacuum = off;

-- Increase maintenance work memory
ALTER SYSTEM SET maintenance_work_mem = '2GB';

-- Increase max parallel workers
ALTER SYSTEM SET max_parallel_workers = ${RESTORE_PARALLEL_WORKERS};
ALTER SYSTEM SET max_parallel_maintenance_workers = ${RESTORE_PARALLEL_WORKERS};

-- Disable synchronous commit temporarily (can be risky)
-- ALTER SYSTEM SET synchronous_commit = off;

-- Reload configuration
SELECT pg_reload_conf();
EOF

log_info "PostgreSQL optimized for restore"

# Perform restore
log_info "Starting data restore (this may take a long time)..."

for DB in $DBLIST; do
    START_TIME_PER_DB=$(get_timestamp)
    log_info "Restoring database started at ${START_TIME_PER_DB} for DATABASE: ${DB}" | tee -a "${SCRIPT_DURATION_FILE}"

    #  Get the last dump file path
    DB_DUMP_LOCATION=$(get_dump_location_for_db "${DB}" "${LAST_DUMP_FILE}")

    export PGPASSWORD="${POSTGRES_PASSWORD}"
    # Set SSL mode for PostgreSQL connection
    set_pgsslmode_for_host "${POSTGRES_HOST}"

    if [ -d "${DB_DUMP_LOCATION}" ]; then
        # Directory format - supports parallel restore
        log_info "Restoring from directory format with ${RESTORE_PARALLEL_WORKERS} parallel workers..."
    
        retry_command "${MAX_RETRIES}" \
            "pg_restore -h ${POSTGRES_HOST} \
                        -p ${POSTGRES_PORT} \
                        -U ${POSTGRES_USER} \
                        -d ${DB} \
                        -Fd \
                        -j ${RESTORE_PARALLEL_WORKERS} \
                        --verbose \
                        --no-owner \
                        --no-privileges \
                        ${DB_DUMP_LOCATION}"
    
    elif [[ "${DB_DUMP_LOCATION}" == *.dump ]]; then
        # Custom format
        log_info "Restoring from custom format..."
        
        retry_command "${MAX_RETRIES}" \
            "pg_restore -h ${POSTGRES_HOST} \
                        -p ${POSTGRES_PORT} \
                        -U ${POSTGRES_USER} \
                        -d ${DB} \
                        -Fc \
                        -j ${RESTORE_PARALLEL_WORKERS} \
                        --verbose \
                        --no-owner \
                        --no-privileges \
                        ${DB_DUMP_LOCATION}"
    
    elif [[ "${DB_DUMP_LOCATION}" == *.sql ]]; then
        # Plain SQL format
        log_info "Restoring from SQL file..."
    
        retry_command "${MAX_RETRIES}" \
            "psql -h ${POSTGRES_HOST} \
                -p ${POSTGRES_PORT} \
                -U ${POSTGRES_USER} \
                -d ${DB} \
                -f ${DB_DUMP_LOCATION}"
    else
        log_error "Unsupported dump format: ${DB_DUMP_LOCATION}"
        exit 1
    fi

    RESTORE_EXIT_CODE=$?

    if [ $RESTORE_EXIT_CODE -eq 0 ]; then
        END_TIME_PER_DB=$(get_timestamp)
        log_success "Data restore completed successfully at ${END_TIME_PER_DB} for DATABASE: ${DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"

        # Run ANALYZE to update statistics
        log_info "Analyzing restored tables..."
        execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "ANALYZE;"
    
        # Update migration status
        update_migration_status "restore_data" "completed" "Data restore completed successfully for DATABASE ${DB}"
    else
        log_error "Data restore failed"
        update_migration_status "restore_data" "failed" "Data restore failed for DATABASE ${DB}"
        exit 1
    fi
done

# Restore PostgreSQL settings
log_info "Restoring PostgreSQL settings..."

# Set SSL mode for PostgreSQL connection
set_pgsslmode_for_host "${POSTGRES_HOST}"
psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" <<EOF
-- Re-enable autovacuum
ALTER SYSTEM SET autovacuum = on;

-- Reset maintenance work memory
ALTER SYSTEM RESET maintenance_work_mem;

-- Reset parallel workers
ALTER SYSTEM RESET max_parallel_workers;
ALTER SYSTEM RESET max_parallel_maintenance_workers;

-- Re-enable synchronous commit
ALTER SYSTEM SET synchronous_commit = on;

-- Reload configuration
SELECT pg_reload_conf();
EOF

for DB in $DBLIST; do
    log_info "Verifying restored data for DATABASE: ${DB}..."
    
    # Get table counts
    TABLE_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT COUNT(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema', 'partman');")
    log_info "Tables in PostgreSQL: ${TABLE_COUNT}"

    # Get total row count
    TOTAL_ROWS=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT SUM(n_live_tup) FROM pg_stat_user_tables;")
    log_info "Total rows in PostgreSQL: ${TOTAL_ROWS}"
done

log_success "Data restore process completed!"
exit 0