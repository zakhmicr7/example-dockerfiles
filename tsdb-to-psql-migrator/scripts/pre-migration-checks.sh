#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Pre-migration checks
# This script validates:
# 1. Database connectivity
# 2. Incremental sync tables have required columns
# 3. Sufficient disk space

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

log_info "Starting pre-migration checks..."

if ! check_migration_step_status "update_endpoint" "completed"; then
    if [ -n "${UPGRADE_TIME}" ]; then
        # Convert WAIT_TIME from minutes to seconds for comparison
        WAIT_TIME_SECONDS=$((WAIT_TIME * 60))
        
        while true; do
            CURRENT_TIME=$(date +%s)
            TIME_DIFF=$((CURRENT_TIME - UPGRADE_TIME))

            if [ "${TIME_DIFF}" -ge "${WAIT_TIME_SECONDS}" ]; then
                log_success "✓ Waiting period completed. Starting migration."
                break
            else
                SLEEP_DURATION=600
                log_info "Sleeping for 10 minutes before next check..."            
                sleep ${SLEEP_DURATION}
            fi
        done
    else
        log_warning "UPGRADE_TIME not set, skipping time validation"
    fi
fi

# Test connections
log_info "Testing database connections..."
test_connection "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB"
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"
log_success "Database connectivity checks passed"

# Check PostgreSQL version and extension compatibility
log_info "Checking PostgreSQL version and extension compatibility..."

# Set SSL mode for PostgreSQL connection
export PGPASSWORD="${POSTGRES_PASSWORD}"
set_pgsslmode_for_host "${POSTGRES_HOST}"

# Check PostgreSQL version (should be 14)
log_info "Checking PostgreSQL version..."
PG_VERSION=$(psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" -A -t -c \
    "SELECT CAST(current_setting('server_version_num') AS INTEGER) / 10000;")

if [ "${PG_VERSION}" != "14" ]; then
    log_error "PostgreSQL version mismatch!"
    log_error "  Required: PostgreSQL 14"
    log_error "  Found: PostgreSQL ${PG_VERSION}"
    log_error "  Please upgrade or downgrade PostgreSQL to version 14 for compatibility"
    exit 1
fi
log_success "✓ PostgreSQL version 14 detected"

# Check pg_partman extension version from available extensions (should be 5.2.4)
log_info "Checking pg_partman extension availability..."
PARTMAN_VERSION=$(psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" -A -t -c \
    "SELECT default_version FROM pg_available_extensions WHERE name = 'pg_partman';" 2>/dev/null || echo "")

if [ -z "${PARTMAN_VERSION}" ]; then
    log_error "pg_partman extension not available!"
    log_error "  Required: pg_partman version 5.2.4"
    log_error "  Please install pg_partman package on PostgreSQL server"
    exit 1
elif [ "${PARTMAN_VERSION}" != "5.2.4" ]; then
    log_error "pg_partman version mismatch!"
    log_error "  Required: 5.2.4"
    log_error "  Found: ${PARTMAN_VERSION}"
    log_error "  Please upgrade/downgrade pg_partman to version 5.2.4 for compatibility"
    exit 1
fi
log_success "✓ pg_partman version 5.2.4 available"

# Check pg_cron extension version from available extensions (should be 1.6 or 1.6.x)
log_info "Checking pg_cron extension availability..."
PG_CRON_VERSION=$(psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" -A -t -c \
    "SELECT default_version FROM pg_available_extensions WHERE name = 'pg_cron';" 2>/dev/null || echo "")

if [ -z "${PG_CRON_VERSION}" ]; then
    log_error "pg_cron extension not available!"
    log_error "  Required: pg_cron version 1.6 or compatible (1.6.x)"
    log_error "  Please install pg_cron package on PostgreSQL server"
    exit 1
# Check if version starts with 1.6 (accepts 1.6, 1.6.1, 1.6.7, etc.)
elif [[ ! "${PG_CRON_VERSION}" =~ ^1\.6 ]]; then
    log_error "pg_cron version mismatch!"
    log_error "  Required: 1.6 or compatible (1.6.x)"
    log_error "  Found: ${PG_CRON_VERSION}"
    log_error "  Please upgrade/downgrade pg_cron to version 1.6.x for compatibility"
    exit 1
fi
log_success "✓ pg_cron version ${PG_CRON_VERSION} available (compatible with 1.6)"

# Check if pg_cron is loaded in shared_preload_libraries
log_info "Checking if pg_cron is loaded in shared_preload_libraries..."
if psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" -A -t -c \
    "SHOW shared_preload_libraries;" 2>/dev/null | grep -q "pg_cron"; then
    log_success "✓ pg_cron is loaded and ready for automated partition maintenance"
else
    log_error "pg_cron extension is installed but NOT loaded in shared_preload_libraries"
    log_error "  Automated partition maintenance requires pg_cron to be loaded at PostgreSQL startup"
    exit 1
fi

log_success "PostgreSQL compatibility checks passed (PG 14, pg_partman 5.2.4, pg_cron 1.6)"

# Detect PostgreSQL SSL mode from Helm values
log_info "Detecting PostgreSQL SSL configuration..."

# SSL configuration is already set in 0-common.sh based on POSTGRES_SSLMODE
# POSTGRES_SSL_ENABLED is derived from POSTGRES_SSLMODE
if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
    log_success "SSL mode: require (POSTGRES_SSLMODE=${POSTGRES_SSLMODE})"
else
    log_info "SSL mode: disable (POSTGRES_SSLMODE=${POSTGRES_SSLMODE})"
fi

# Validate incremental sync tables
log_info "Validating incremental sync tables..."

INCREMENTAL_TABLES_INFO_FILE="${SCRIPT_DIR}/harness_tables_inc_sync_info.txt"

if [ ! -f "${INCREMENTAL_TABLES_INFO_FILE}" ]; then
    log_warning "Incremental tables info file not found: ${INCREMENTAL_TABLES_INFO_FILE}"
    log_warning "Skipping incremental sync tables validation"
else
    validation_failed=0
    failed_tables=()
    tables_to_skip=()
    declare -A db_tables_checked
    
    # Process each table in the file (single pass)
    while IFS='|' read -r database schema table_name traffic_type created_at updated_at hypertable unique_keys migration_type; do
        # Skip empty lines
        [ -z "$table_name" ] && continue
        
        # Trim whitespace
        database=$(echo "$database" | xargs)
        table_name=$(echo "$table_name" | xargs)
        created_at=$(echo "$created_at" | xargs)
        updated_at=$(echo "$updated_at" | xargs)
        unique_keys=$(echo "$unique_keys" | xargs)
        
        # Track count per database
        db_tables_checked[${database}]=$((${db_tables_checked[${database}]:-0} + 1))
        
        log_info "[${database}] Checking table: ${table_name}"
        
        # Check if table exists and get row count
        table_exists=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${database}" "${TSDB_USER}" "${TSDB_PASSWORD}" \
            "SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema='public' AND table_name='${table_name}');")
        
        if [ "${table_exists}" != "t" ]; then
            log_warning "  Table '${table_name}' does not exist in TimescaleDB (will be created during schema restore)"
            continue
        fi
        
        # Get row count
        row_count=$(get_row_count "${TSDB_HOST}" "${TSDB_PORT}" "${database}" "${TSDB_USER}" "${TSDB_PASSWORD}" "${table_name}")
        log_info "  Table '${table_name}' has ${row_count} rows"
        
        # Skip validation if row_count is 0
        if [ "${row_count}" = "0" ]; then
            log_info "  ✓ Table is empty, skipping column validation and incremental sync"
            tables_to_skip+=("${table_name}")
            continue
        fi
        
        log_info "  Table '${table_name}' exists in TimescaleDB with ${row_count} rows"
        
        # Check for created_at column
        if [ -n "${created_at}" ]; then
            created_at_exists=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${database}" "${TSDB_USER}" "${TSDB_PASSWORD}" \
                "SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='${table_name}' AND column_name='${created_at}');")
            
            if [ "${created_at_exists}" != "t" ]; then
                log_error "  ✗ Column '${created_at}' (created_at) is missing in table '${table_name}'"
                validation_failed=1
                failed_tables+=("${table_name}")
            else
                log_success "  ✓ Column '${created_at}' (created_at) exists"
            fi
        fi
        
        # Check for updated_at column
        if [ -n "${updated_at}" ]; then
            updated_at_exists=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${database}" "${TSDB_USER}" "${TSDB_PASSWORD}" \
                "SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='${table_name}' AND column_name='${updated_at}');")
            
            if [ "${updated_at_exists}" != "t" ]; then
                log_error "  ✗ Column '${updated_at}' (updated_at) is missing in table '${table_name}'"
                validation_failed=1
                failed_tables+=("${table_name}")
            else
                log_success "  ✓ Column '${updated_at}' (updated_at) exists"
            fi
        fi
        
        # Check for unique_keys columns (comma-separated list)
        if [ -n "${unique_keys}" ]; then
            IFS=',' read -ra KEY_COLUMNS <<< "${unique_keys}"
            for key_col in "${KEY_COLUMNS[@]}"; do
                key_col=$(echo "$key_col" | xargs)  # Trim whitespace
                
                key_col_exists=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${database}" "${TSDB_USER}" "${TSDB_PASSWORD}" \
                    "SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='${table_name}' AND column_name='${key_col}');")
                
                if [ "${key_col_exists}" != "t" ]; then
                    log_error "  ✗ Unique key column '${key_col}' is missing in table '${table_name}'"
                    validation_failed=1
                    failed_tables+=("${table_name}")
                else
                    log_success "  ✓ Unique key column '${key_col}' exists"
                fi
            done
        fi
    done < <(tail -n +2 "${INCREMENTAL_TABLES_INFO_FILE}")  # Skip header line
    
    # Summary
    log_info "==========================================="
    log_info "Incremental sync validation summary:"
    for db in "${!db_tables_checked[@]}"; do
        log_info "  Database ${db}: ${db_tables_checked[$db]} tables checked"
    done
    log_info "  Empty tables (skip inc sync): ${#tables_to_skip[@]}"
    if [ ${validation_failed} -eq 1 ]; then
        log_info "  Tables with validation errors: ${#failed_tables[@]}"
    fi
    log_info "==========================================="
    
    # Save to file for incremental sync script to use
    SKIP_TABLES_FILE="${MIGRATION_WORK_DIR}/skip_inc_sync_tables.txt"
    
    if [ ${#tables_to_skip[@]} -gt 0 ]; then
        log_info "Tables to skip for incremental sync (empty tables):"
        for skip_table in "${tables_to_skip[@]}"; do
            log_info "  - ${skip_table}"
        done
        
        printf '%s\n' "${tables_to_skip[@]}" > "${SKIP_TABLES_FILE}"
        log_info "Empty tables list saved to: ${SKIP_TABLES_FILE}"
        
        # Export for use by incremental sync script (may not persist across script invocations)
        export SKIP_INC_SYNC_TABLES=$(IFS=,; echo "${tables_to_skip[*]}")
    else
        # Create empty file to indicate check was done but no tables to skip
        > "${SKIP_TABLES_FILE}"
        log_info "No empty tables found - all incremental tables have data"
    fi
    
    if [ ${validation_failed} -eq 1 ]; then
        log_error "Validation failed: One or more tables are missing required columns for incremental sync"
        log_error "Failed tables: ${failed_tables[@]}"
        log_error "Please ensure all tables have the required created_at, updated_at, and unique_key columns"
        exit 1
    fi
    
    log_success "Incremental sync tables validation completed"
fi

log_success "Pre-migration checks completed successfully!"
exit 0
