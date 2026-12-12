#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Generic script to copy tables in parallel from TimescaleDB to PostgreSQL
# Usage: parallel-copy-tables.sh <tables_list_file> [max_parallel_jobs]
# 
# Input file format: schema|table (one per line)
# Example:
#   public|metrics
#   timeseries|cpu_usage

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

# Input validation
if [ $# -lt 1 ]; then
    log_error "Usage: $0 <tables_list_file> [max_parallel_jobs]"
    log_error "  tables_list_file: File containing schema|table entries (one per line)"
    log_error "  max_parallel_jobs: Optional, defaults to MAX_PARALLEL_JOBS env var or 4"
    exit 1
fi

TABLES_LIST_FILE="$1"
MAX_PARALLEL_JOBS="${2:-${MAX_PARALLEL_JOBS:-4}}"
FAILED_TABLES_FILE="${MIGRATION_WORK_DIR}/failed_tables_$$.txt"
touch "${FAILED_TABLES_FILE}"

EXTERNAL_FAILED_TABLES_FILE="${EXTERNAL_FAILED_TABLES_FILE:-}"

if [ ! -f "${TABLES_LIST_FILE}" ]; then
    log_error "Tables list file not found: ${TABLES_LIST_FILE}"
    exit 1
fi

log_info "Starting parallel table copy process..."
log_info "Tables list: ${TABLES_LIST_FILE}"
log_info "Max parallel jobs: ${MAX_PARALLEL_JOBS}"

# Test connections
TIMESCALE_READ_HOST="${SECONDARY_TSDB_HOST}"
TIMESCALE_READ_PORT="${SECONDARY_TSDB_PORT}"

if test_connection "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" ; then
    log_info "TimescaleDB read-replica connection test successful"
else
    log_error "TimescaleDB read-replica connection test failed"
    log_info "Trying connection test with primary timescale"
    TIMESCALE_READ_HOST="${TSDB_HOST}"
    TIMESCALE_READ_PORT="${TSDB_PORT}"

    if test_connection "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" ; then
        log_info "TimescaleDB primary connection test successful"
    else
        log_error "TimescaleDB primary connection test failed"
        exit 1
    fi
fi
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

# Count total tables
TOTAL_TABLES=$(grep -v '^[[:space:]]*\(#\|$\)' "${TABLES_LIST_FILE}" | wc -l | xargs)
log_info "Found ${TOTAL_TABLES} tables to copy"

if [ "${TOTAL_TABLES}" -eq 0 ]; then
    log_warning "No tables to copy. Exiting."
    exit 0
fi

# ============================================================================
# STEP 1: TRUNCATE ALL TABLES IN PARALLEL
# ============================================================================
log_info "========================================"
log_info "STEP 1: Truncating all tables in parallel"
log_info "========================================"

TRUNCATE_FAILED_FILE="${MIGRATION_WORK_DIR}/truncate_failed.txt"
> "${TRUNCATE_FAILED_FILE}"

# Function to truncate a single table
truncate_table() {
    local schema="$1"
    local table="$2"
    local failed_file="$3"
    
    if execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "TRUNCATE TABLE ${schema}.${table} CASCADE;" 2>/dev/null; then
        return 0
    else
        echo "${schema}|${table}" >> "${failed_file}"
        return 1
    fi
}
export -f truncate_table

# Truncate all tables in parallel
while IFS='|' read -r schema table; do
    [[ -z "$schema" || -z "$table" || "$schema" =~ ^[[:space:]]*# ]] && continue
    schema=$(echo "$schema" | xargs)
    table=$(echo "$table" | xargs)
    
    truncate_table "${schema}" "${table}" "${TRUNCATE_FAILED_FILE}" &
    
    # Limit parallel jobs
    while [ $(jobs -r | wc -l) -ge ${MAX_PARALLEL_JOBS} ]; do
        sleep 0.1
    done
done < "${TABLES_LIST_FILE}"

# Wait for all truncates to complete
wait

# Check for failures and retry
if [ -s "${TRUNCATE_FAILED_FILE}" ]; then
    FAILED_COUNT=$(wc -l < "${TRUNCATE_FAILED_FILE}")
    log_warning "${FAILED_COUNT} tables failed to truncate - retrying..."
    
    RETRY_FAILED_FILE="${MIGRATION_WORK_DIR}/truncate_retry_failed.txt"
    > "${RETRY_FAILED_FILE}"
    
    while IFS='|' read -r schema table; do
        [[ -z "$schema" || -z "$table" ]] && continue
        
        truncate_error_file="${MIGRATION_WORK_DIR}/truncate_error_${schema}_${table}_$$.log"
        if execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "TRUNCATE TABLE ${schema}.${table} CASCADE;" 2>"${truncate_error_file}"; then
            log_info "  Retry succeeded: ${schema}.${table}"
            rm -f "${truncate_error_file}"
        else
            log_warning "  Retry failed: ${schema}.${table}"
            if [ -f "${truncate_error_file}" ] && [ -s "${truncate_error_file}" ]; then
                while IFS= read -r err_line; do
                    log_error "    ${err_line}"
                done < <(head -20 "${truncate_error_file}")
            fi
            echo "${schema}|${table}" >> "${RETRY_FAILED_FILE}"
            if [ -n "${EXTERNAL_FAILED_TABLES_FILE}" ]; then
                {
                    echo "[FAILED] db=${POSTGRES_DATABASE} table=${schema}.${table} phase=truncate"
                    if [ -f "${truncate_error_file}" ] && [ -s "${truncate_error_file}" ]; then
                        head -20 "${truncate_error_file}" | sed 's/^/  /'
                    else
                        echo "  Failed to truncate table after retry"
                    fi
                    echo ""
                } >> "${EXTERNAL_FAILED_TABLES_FILE}"
            fi
            rm -f "${truncate_error_file}"
        fi
    done < "${TRUNCATE_FAILED_FILE}"
    
    if [ -s "${RETRY_FAILED_FILE}" ]; then
        FINAL_FAILED=$(wc -l < "${RETRY_FAILED_FILE}")
        log_error "${FINAL_FAILED} tables still failed after retry!"
        log_error "This may cause duplicate key errors during copy."
    else
        log_success "All tables truncated successfully after retry"
    fi
else
    log_success "All tables truncated successfully"
fi

log_info "Truncate phase completed"
log_info ""

# ============================================================================
# STEP 2: COPY ALL TABLES IN PARALLEL
# ============================================================================
log_info "========================================"
log_info "STEP 2: Copying all tables in parallel"
log_info "========================================"

# Function to copy a single table
copy_table() {
    local schema="$1"
    local table="$2"
    local current_count="$3"
    local total="$4"
    
    local log_prefix="[${current_count}/${total}] ${schema}.${table}"
    
    log_info "${log_prefix}: Starting copy..."
    
    # Step 1: Get column list from source
    log_info "${log_prefix}: Getting column list..."
    COLUMNS_QUERY="SELECT column_name FROM information_schema.columns WHERE table_schema='${schema}' AND table_name='${table}' ORDER BY ordinal_position;"
    local col_error_file="${MIGRATION_WORK_DIR}/col_error_${schema}_${table}_$$.log"
    COLUMNS=$(execute_sql "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "${COLUMNS_QUERY}" 2>"${col_error_file}")
    
    if [ -z "$COLUMNS" ]; then
        log_error "${log_prefix}: Failed to get column list"
        if [ -f "${col_error_file}" ] && [ -s "${col_error_file}" ]; then
            log_error "Error details:"
            while IFS= read -r err_line; do
                log_error "  ${err_line}"
            done < <(head -20 "${col_error_file}")
        fi
        echo "${schema}.${table} (get_columns)" >> "${FAILED_TABLES_FILE}"
        if [ -n "${EXTERNAL_FAILED_TABLES_FILE}" ]; then
            {
                echo "[FAILED] db=${POSTGRES_DATABASE} table=${schema}.${table} phase=get_columns"
                if [ -f "${col_error_file}" ] && [ -s "${col_error_file}" ]; then
                    head -20 "${col_error_file}" | sed 's/^/  /'
                else
                    echo "  Failed to get column list from source (no error details captured)"
                fi
                echo ""
            } >> "${EXTERNAL_FAILED_TABLES_FILE}"
        fi
        rm -f "${col_error_file}"
        return 1
    fi
    rm -f "${col_error_file}"
    
    COLUMNS_LIST=$(echo "$COLUMNS" | tr '\n' ',' | sed 's/,$//')
    log_info "${log_prefix}: Columns: ${COLUMNS_LIST}"
    
    # Step 2: Copy data using CSV format for performance
    log_info "${log_prefix}: Copying data..."
    START_TIME=$(get_timestamp)
    
    # Set SSL mode for TimescaleDB source connection
    set_pgsslmode_for_host "${TIMESCALE_READ_HOST}"
    local tsdb_ssl_mode="${PGSSLMODE}"
    
    # Set SSL mode for PostgreSQL target connection
    set_pgsslmode_for_host "${POSTGRES_HOST}"
    local pg_ssl_mode="${PGSSLMODE}"
    
    # Copy data with proper SSL modes
    # Note: Keep stderr separate from data stream to avoid mixing errors with CSV data
    local copy_error_file="${MIGRATION_WORK_DIR}/copy_error_${schema}_${table}_$$.log"
    
    if (PGPASSWORD="${TSDB_PASSWORD}" PGSSLMODE="${tsdb_ssl_mode}" psql -h "${TIMESCALE_READ_HOST}" -p "${TIMESCALE_READ_PORT}" -U "${TSDB_USER}" -d "${TSDB_DATABASE}" -c "COPY (SELECT ${COLUMNS_LIST} FROM ${schema}.${table}) TO STDOUT WITH (FORMAT csv)" 2>"${copy_error_file}") | \
        (PGPASSWORD="${POSTGRES_PASSWORD}" PGSSLMODE="${pg_ssl_mode}" psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "${POSTGRES_DATABASE}" -c "COPY ${schema}.${table}(${COLUMNS_LIST}) FROM STDIN WITH (FORMAT csv)" 2>>"${copy_error_file}"); then
        
        # Clean up error log on success
        rm -f "${copy_error_file}"
        
        END_TIME=$(get_timestamp)
        
        # Get row count from target
        ROW_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "SELECT COUNT(*) FROM ${schema}.${table};")
        
        log_success "${log_prefix}: Copy completed - ${ROW_COUNT} rows"
        log_success "Data copy completed for ${schema}.${table} at ${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
        calculate_duration "${START_TIME}" "${END_TIME}" | tee -a "${SCRIPT_DURATION_FILE}"
    else
        log_error "${log_prefix}: Failed to copy data"
        # Show error details if available
        if [ -f "${copy_error_file}" ] && [ -s "${copy_error_file}" ]; then
            log_error "Error details:"
            while IFS= read -r err_line; do
                log_error "  ${err_line}"
            done < <(head -20 "${copy_error_file}")
            if [ -n "${EXTERNAL_FAILED_TABLES_FILE}" ]; then
                {
                    echo "[FAILED] db=${POSTGRES_DATABASE} table=${schema}.${table} phase=copy_data"
                    head -20 "${copy_error_file}" | sed 's/^/  /'
                    echo ""
                } >> "${EXTERNAL_FAILED_TABLES_FILE}"
            fi
            rm -f "${copy_error_file}"
        else
            if [ -n "${EXTERNAL_FAILED_TABLES_FILE}" ]; then
                {
                    echo "[FAILED] db=${POSTGRES_DATABASE} table=${schema}.${table} phase=copy_data"
                    echo "  Unknown error (no error details captured)"
                    echo ""
                } >> "${EXTERNAL_FAILED_TABLES_FILE}"
            fi
        fi
        echo "${schema}.${table} (copy_data)" >> "${FAILED_TABLES_FILE}"
        return 1
    fi
    
    return 0
}

# Export function and variables for parallel execution
export -f copy_table
export FAILED_TABLES_FILE
export EXTERNAL_FAILED_TABLES_FILE

# Process tables in parallel
CURRENT_COUNT=0
while IFS='|' read -r schema table; do
    # Skip empty lines and comments
    if [[ -z "$schema" || -z "$table" || "$schema" =~ ^[[:space:]]*# ]]; then
        continue
    fi
    
    # Trim whitespace
    schema=$(echo "$schema" | xargs)
    table=$(echo "$table" | xargs)
    
    CURRENT_COUNT=$((CURRENT_COUNT + 1))
    
    # Process in background with job control
    copy_table "$schema" "$table" "$CURRENT_COUNT" "$TOTAL_TABLES" &
    
    # Limit parallel jobs
    while [ $(jobs -r | wc -l) -ge ${MAX_PARALLEL_JOBS} ]; do
        sleep 1
    done
    
done < "${TABLES_LIST_FILE}"

# Wait for all background jobs to complete
log_info "Waiting for all copy jobs to complete..."
wait

# Check for failed tables
FAILED_TABLES=()
if [ -f "${FAILED_TABLES_FILE}" ] && [ -s "${FAILED_TABLES_FILE}" ]; then
    mapfile -t FAILED_TABLES < "${FAILED_TABLES_FILE}"
fi

# Retry failed tables in single-threaded mode
if [ ${#FAILED_TABLES[@]} -gt 0 ]; then
    log_warning "=========================================="
    log_warning "Retrying Failed Tables (Single-threaded)"
    log_warning "=========================================="
    log_info "Found ${#FAILED_TABLES[@]} failed tables, retrying sequentially..."
    
    # Clear the failed tables file for retry tracking
    > "${FAILED_TABLES_FILE}"
    
    # Extract unique schema|table from failed entries (remove error type suffix)
    declare -A UNIQUE_FAILED_TABLES
    for failed_entry in "${FAILED_TABLES[@]}"; do
        # Extract schema.table from entries like "schema.table (error_type)"
        table_name=$(echo "$failed_entry" | sed 's/ (.*//')
        schema=$(echo "$table_name" | cut -d'.' -f1)
        table=$(echo "$table_name" | cut -d'.' -f2)
        UNIQUE_FAILED_TABLES["${schema}|${table}"]=1
    done
    
    # Retry each table sequentially
    RETRY_COUNT=0
    for table_key in "${!UNIQUE_FAILED_TABLES[@]}"; do
        IFS='|' read -r schema table <<< "$table_key"
        RETRY_COUNT=$((RETRY_COUNT + 1))
        
        log_info "=========================================="
        log_info "Retry [${RETRY_COUNT}/${#UNIQUE_FAILED_TABLES[@]}]: ${schema}.${table}"
        log_info "=========================================="
        
        # Call copy_table directly (not in background)
        copy_table "$schema" "$table" "$RETRY_COUNT" "${#UNIQUE_FAILED_TABLES[@]}" || true
    done
    
    # Re-check for failed tables after retry
    FAILED_TABLES=()
    if [ -f "${FAILED_TABLES_FILE}" ] && [ -s "${FAILED_TABLES_FILE}" ]; then
        mapfile -t FAILED_TABLES < "${FAILED_TABLES_FILE}"
    fi
fi

# Final summary
log_info "=========================================="
log_info "Table Copy Summary"
log_info "=========================================="
log_info "Total tables: ${TOTAL_TABLES}"
log_info "Successfully copied: $((TOTAL_TABLES - ${#FAILED_TABLES[@]}))"
log_info "Failed: ${#FAILED_TABLES[@]}"

if [ ${#FAILED_TABLES[@]} -gt 0 ]; then
    log_error "Tables that failed even after retry:"
    for failed_table in "${FAILED_TABLES[@]}"; do
        log_error "  - ${failed_table}"
    done
    rm -f "${FAILED_TABLES_FILE}"
    exit 1
else
    log_success "All tables copied successfully!"
    rm -f "${FAILED_TABLES_FILE}"
fi

exit 0