#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Main migration orchestration script
# Coordinates the entire TimescaleDB to PostgreSQL migration process
# All steps run SEQUENTIALLY to ensure data consistency

set -e
set +x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

# Banner
cat << 'EOF'
╔═══════════════════════════════════════════════════════════╗
║  TimescaleDB to PostgreSQL Migration Tool                 ║
║  Version 1.0 - Sequential Execution                       ║
╚═══════════════════════════════════════════════════════════╝
EOF

log_info "Migration logs will be stored in: ${LOG_DIR}"
log_info "Current log file: ${CURRENT_LOG_FILE}"
log_info "Master log file: ${MASTER_LOG_FILE}"
log_info "Starting migration process..."


# Validate environment
log_info "Step 0: Validating environment..."
if ! validate_env; then
    log_error "Environment validation failed. Please check your configuration."
    exit 1
fi

# print env variables
log_info "TSDB_URI=${TSDB_URI}"
log_info "SECONDARY_TSDB_URI=${SECONDARY_TSDB_URI}"
log_info "POSTGRES_URI=${POSTGRES_URI}"


if [ "${MIGRATION_ENABLED}" != "true" ]; then
    log_info "Migration is disabled. Skipping migration process."
    exit 0
fi

# Check if migration is already completed
if is_migration_completed; then
    log_warning "Migration has already been completed!"
    if check_migration_step_status "cutover_full_copy" "failed"; then
        log_error "=========================================="
        log_error "Full table copy had some failure(s):"
        log_error "=========================================="
        if [ -f "${FULL_COPY_FAILED_FILE}" ] && [ -s "${FULL_COPY_FAILED_FILE}" ]; then
            while IFS= read -r line; do
                log_error "${line}"
            done < "${FULL_COPY_FAILED_FILE}"
        else
            log_error "No failed tables found. Need to check migration logs for more details."
        fi
    fi
    exit 0
fi

# Pre-migration checks
log_info "==========================================="
log_info "Running Pre-Migration Checks"
log_info "==========================================="
if [ "${SKIP_PRE_MIGRATION_CHECKS}" != "true" ]; then
    if ! bash "${SCRIPT_DIR}/pre-migration-checks.sh"; then
        log_error "Pre-migration checks failed - stopping migration"
        exit 1
    fi
    log_success "Pre-migration checks passed"
else
    log_info "Skipping pre-migration checks (SKIP_PRE_MIGRATION_CHECKS=true)"
fi

# Get list of databases to scan
export DBLIST=$(get_db_list "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" | tail -n1)

if [ -z "${DBLIST}" ]; then
    log_error "No databases found to scan. Migrator will only update timescale endpoint."
else
    log_info "Databases to scan: ${DBLIST}"
    for DB in $DBLIST; do
      execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "postgres" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "SELECT 1 FROM pg_database WHERE datname='${DB}'" | grep -q 1 || \
      execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "postgres" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "CREATE DATABASE \"${DB}\"";
    done
fi

# Create work directory
mkdir -p "${MIGRATION_WORK_DIR}"

# ============================================================
# SEQUENTIAL EXECUTION - Each step must complete before next
# ============================================================

# Step 1: Extract Schema
log_info "=========================================="
log_info "Step 1: Extracting schema from TimescaleDB"
log_info "=========================================="

if [ "${SKIP_SCHEMA_EXTRACT}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Schema Extraction Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    for DB in $DBLIST; do
        START_TIME_PER_DB=$(get_timestamp)
        log_info "Extracting schema for database: ${DB} started at ${START_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"

        export TSDB_DATABASE=${DB}
        export POSTGRES_DATABASE=${DB}

        if ! bash "${SCRIPT_DIR}/1-extract-schema.sh"; then
            log_error "Schema extraction failed for database: ${DB}"
            exit 1
        fi

        END_TIME_PER_DB=$(get_timestamp)
        log_success "Schema extraction completed for database: ${DB} at ${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
    done

    END_TIME=$(get_timestamp)
    log_success "Step 1 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping schema extraction (SKIP_SCHEMA_EXTRACT=true)"
fi

# Step 2: Recreate Functions
log_info "=========================================="
log_info "Step 2: Recreating functions with correct logic"
log_info "=========================================="

if [ "${SKIP_FUNCTION_RECREATION}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Function Recreation Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    for DB in $DBLIST; do
        START_TIME_PER_DB=$(get_timestamp)
        log_info "Recreating functions for database: ${DB} started at ${START_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"

        export TSDB_DATABASE=${DB}
        export POSTGRES_DATABASE=${DB}

        if ! bash "${SCRIPT_DIR}/2-recreate-functions.sh"; then
            log_error "Function recreation failed for database: ${DB}"
            exit 1
        fi

        END_TIME_PER_DB=$(get_timestamp)
        log_success "Function recreation completed for database: ${DB} at ${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
    done

    END_TIME=$(get_timestamp)
    log_success "Step 2 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping function recreation (SKIP_FUNCTION_RECREATION=true)"
fi

# Step 3: Recreate Hypertables/Partitions
log_info "=========================================="
log_info "Step 3: Recreating hypertables and partitions"
log_info "=========================================="

if [ "${SKIP_HYPERTABLE_RECREATION}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Hypertable Recreation Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    for DB in $DBLIST; do
        START_TIME_PER_DB=$(get_timestamp)
        log_info "Recreating hypertables for database: ${DB} started at ${START_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"

        export TSDB_DATABASE=${DB}
        export POSTGRES_DATABASE=${DB}

        if ! bash "${SCRIPT_DIR}/3-recreate-hypertables.sh"; then
            log_error "Hypertable recreation failed for database: ${DB}"
            exit 1
        fi

        END_TIME_PER_DB=$(get_timestamp)
        log_success "Hypertable recreation completed for database: ${DB} at ${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
    done

    END_TIME=$(get_timestamp)
    log_success "Step 3 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping hypertable recreation (SKIP_HYPERTABLE_RECREATION=true)"
fi

# Step 4: Create CronJob
log_info "=========================================="
log_info "Step 4: Creating cronJob to create hypertables"
log_info "=========================================="

if [ "${SKIP_CRONJOB_CREATION}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "CronJob Creation Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Creating cronJob ..."
    export TSDB_DATABASE="postgres"
    export POSTGRES_DATABASE="postgres"

    if ! bash "${SCRIPT_DIR}/4-recreate-cronjob.sh" "DBLIST=${DBLIST}"; then
        log_error "CronJob creation failed"
        exit 1
    fi

    END_TIME=$(get_timestamp)
    log_success "Step 4 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping cronJob creation (SKIP_CRONJOB_CREATION=true)"
fi

# Step 5: Dump Data
log_info "=========================================="
log_info "Step 5: Dumping data from TimescaleDB"
log_info "=========================================="

if [ "${SKIP_DUMP}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Data Dump Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Taking dump of data from TimescaleDB..."
    export TSDB_DATABASE="postgres"
    export POSTGRES_DATABASE="postgres"

    if ! bash "${SCRIPT_DIR}/5-dump-data.sh" "DBLIST=${DBLIST}"; then
        log_error "Data dump failed - stopping migration"
        exit 1
    fi

    END_TIME=$(get_timestamp)
    log_success "Step 5 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping data dump (SKIP_DUMP=true)"
fi

# Step 6: Restore Data
log_info "=========================================="
log_info "Step 6: Restoring data to PostgreSQL"
log_info "=========================================="

if [ "${SKIP_RESTORE}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Data Restore Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Restoring data to PostgreSQL..."
    export TSDB_DATABASE="postgres"
    export POSTGRES_DATABASE="postgres"

    if ! bash "${SCRIPT_DIR}/6-restore-data.sh" "DBLIST=${DBLIST}"; then
        log_error "Data restore failed - stopping migration"
        exit 1
    fi

    END_TIME=$(get_timestamp)
    log_success "Step 6 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping data restore (SKIP_RESTORE=true)"
fi

# Step 7: Migrate hypertables
log_info "=========================================="
log_info "Step 7: Migrating hypertables"
log_info "=========================================="

if [ "${SKIP_HYPER_TABLE_MIGRATION}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Hypertable Migration Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    for DB in $DBLIST; do
        START_TIME_PER_DB=$(get_timestamp)
        log_info "Migrating hypertables for database: ${DB} started at ${START_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        export TSDB_DATABASE=${DB}
        export POSTGRES_DATABASE=${DB}

        if ! bash "${SCRIPT_DIR}/7-migrate-hypertables.sh"; then
            log_error "Hypertable migration failed for {$DB} - you may need to run it manually"
            exit 1
        fi

        END_TIME_PER_DB=$(get_timestamp)
        log_success "Hypertable migration completed for ${DB} at ${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME_PER_DB}" "${END_TIME_PER_DB}" | tee -a "${SCRIPT_DURATION_FILE}"
    done

    END_TIME=$(get_timestamp)
    log_success "Step 7 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping hypertable migration (SKIP_HYPER_TABLE_MIGRATION=true)"
fi

# Step 8: Validation (if enabled)
log_info "=========================================="
log_info "Step 8: Validating migration"
log_info "=========================================="

if [ "${SKIP_VALIDATION}" != "true" ]; then
    if check_migration_step_status "update_endpoint" "completed"; then
        log_info "TimescaleDB endpoint has already been updated for services."
        log_info "This step is expected to be run before endpoint update step."
    else
        START_TIME=$(get_timestamp) 
        log_info "Validation Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
        
        log_info "Validating migration..."
        export TSDB_DATABASE="postgres"
        export POSTGRES_DATABASE="postgres"
        
        if ! bash "${SCRIPT_DIR}/8-validate.sh"; then
            log_error "Validation reported issues - please review"
            exit 1
        fi
        
        END_TIME=$(get_timestamp)
        log_success "Step 8 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    fi
else
    log_info "Skipping validation (SKIP_VALIDATION=true)"
fi

# Step 9: Update TSDB Endpoint (if enabled)
log_info "=========================================="
log_info "Step 9: Update TSDB Endpoint"
log_info "=========================================="

if [ "${SKIP_ENDPOINT_UPDATE}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Endpoint Update Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Update TSDB Endpoint..."
    if ! bash "${SCRIPT_DIR}/9-update-endpoints.sh"; then
        log_error "Endpoint update failed - please check manually"
        exit 1
    fi
    
    END_TIME=$(get_timestamp)
    log_success "Step 9 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping endpoint update (SKIP_ENDPOINT_UPDATE=true)"
fi

# Step 10: Cutover Data Migration (if enabled)
log_info "=========================================="
log_info "Step 10: Incremental Sync"
log_info "=========================================="

if [ "${SKIP_INCREMENTAL_SYNC}" != "true" ]; then
    START_TIME=$(get_timestamp)
    log_info "Incremental Sync Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Incremental Sync..."
    if ! bash "${SCRIPT_DIR}/10-incremental-sync.sh" "DBLIST=${DBLIST}"; then
        log_error "Incremental Sync failed - please check manually"
        exit 1
    fi

    END_TIME=$(get_timestamp)
    log_success "Step 10 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping incremental sync (SKIP_INCREMENTAL_SYNC=true)"
fi

# Step 11: Validation (if enabled)
log_info "=========================================="
log_info "Step 11: Validating migration"
log_info "=========================================="

if [ "${SKIP_VALIDATION}" != "true" ]; then
    START_TIME=$(get_timestamp) 
    log_info "Validation Process Started at ${START_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    
    log_info "Validating migration..."
    export TSDB_DATABASE="postgres"
    export POSTGRES_DATABASE="postgres"
    
    if ! bash "${SCRIPT_DIR}/8-validate.sh"; then
        log_error "Validation reported issues - please review"
        exit 1
    fi
    
    END_TIME=$(get_timestamp)
    log_success "Step 11 completed at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
else
    log_info "Skipping validation (SKIP_VALIDATION=true)"
fi

# Mark migration as completed
log_info "=========================================="
log_info "Finalizing migration"
log_info "=========================================="

if ! bash "${SCRIPT_DIR}/finalize-migration.sh"; then
    log_error "Finalization failed - please check manually"
    exit 1
fi

# Migration summary
log_success "╔═══════════════════════════════════════════════════════════╗"
log_success "║  MIGRATION COMPLETED SUCCESSFULLY!                        ║"
log_success "╚═══════════════════════════════════════════════════════════╝"

log_info ""
log_info "Next Steps:"
log_info "1. Review migration logs: ${CURRENT_LOG_FILE}"
log_info "2. Review master log: ${MASTER_LOG_FILE}"
log_info "3. Test your application with the new PostgreSQL database"
log_info "4. Update service endpoints: ${SCRIPT_DIR}/9-update-endpoints.sh"
log_info "5. After verification, scale down TimescaleDB"
log_info ""
log_info "Migration artifacts stored in: ${MIGRATION_WORK_DIR}"
log_info "Migration status: ${MIGRATION_STATUS_FILE}"
log_info "Log directory: ${LOG_DIR}"

exit 0
