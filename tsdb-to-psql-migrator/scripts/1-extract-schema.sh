#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Extract schema from TimescaleDB and restore to PostgreSQL
# This script:
# 1. Dumps schema from TimescaleDB (TSDB_HOST)
# 2. Restores schema to PostgreSQL (POSTGRES_HOST)
# 3. Logs errors but continues execution

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

SCHEMA_FILE="${MIGRATION_WORK_DIR}/schemas/${TSDB_DATABASE}_schema.sql"

mkdir -p "${MIGRATION_WORK_DIR}/schemas"
> "${SCHEMA_FILE}"

log_info "Starting schema extraction and restoration for database: ${TSDB_DATABASE}..."
log_info "Migration Work Directory: ${MIGRATION_WORK_DIR}"

# Test connections
test_connection "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" || exit 1
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL" || exit 1

# Extract schema from TimescaleDB
log_info "Dumping schema from TimescaleDB (${TSDB_HOST})..."
export PGPASSWORD="${TSDB_PASSWORD}"

# Set SSL mode for TimescaleDB connection
set_pgsslmode_for_host "${TSDB_HOST}"
log_info "Using SSL mode for TimescaleDB: ${PGSSLMODE}"

if pg_dump -h "${TSDB_HOST}" -p "${TSDB_PORT}" -U "${TSDB_USER}" -d "${TSDB_DATABASE}" \
    --schema-only \
    --exclude-schema=_timescaledb_* \
    --no-owner \
    -f "${SCHEMA_FILE}"; then
    log_success "Schema dumped successfully to ${SCHEMA_FILE}"
else
    log_error "Failed to dump schema from TimescaleDB"
    update_migration_status "extract_schema" "failed" "Schema dump failed for DATABASE ${TSDB_DATABASE}"
    exit 1
fi

# Show schema file size
SCHEMA_SIZE=$(du -h "${SCHEMA_FILE}" | cut -f1)
log_info "Schema file size: ${SCHEMA_SIZE}"

# Restore schema to PostgreSQL
log_info "Restoring schema to PostgreSQL (${POSTGRES_HOST})..."
log_info "Note: Errors will be logged but execution will continue"

execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "CREATE EXTENSION IF NOT EXISTS hstore;"

# Restore with error handling - continue on errors
execute_sql_file "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "${SCHEMA_FILE}" 2>&1 | while IFS= read -r line; do
    if [[ $line == *"ERROR"* ]]; then
        log_warning "Schema restore error: $line"
    elif [[ $line == *"NOTICE"* ]] || [[ $line == *"WARNING"* ]]; then
        log_info "Schema restore notice: $line"
    fi
done

# Check if restore completed (even with errors)
if [ ${PIPESTATUS[0]} -eq 0 ] || [ ${PIPESTATUS[0]} -eq 3 ]; then
    # Exit code 0 = success, 3 = some errors but continued
    log_success "Schema restore completed for database: ${TSDB_DATABASE} (check logs for any errors)"
else
    log_warning "Schema restore completed with some issues for database: ${TSDB_DATABASE} (check logs)"
fi

# Verify what was created in PostgreSQL
log_info "Verifying schema in PostgreSQL..."

PG_TABLE_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 'public';")

PG_FUNCTION_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "SELECT COUNT(*) FROM pg_proc p 
JOIN pg_namespace n ON p.pronamespace = n.oid 
WHERE n.nspname = 'public';")

PG_INDEX_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public';")

log_info "PostgreSQL schema contents:"
log_info "  - Tables: ${PG_TABLE_COUNT}"
log_info "  - Functions: ${PG_FUNCTION_COUNT}"
log_info "  - Indexes: ${PG_INDEX_COUNT}"

# Get TimescaleDB counts for comparison
log_info "Comparing with TimescaleDB..."
export PGPASSWORD="${TSDB_PASSWORD}"

TSDB_TABLE_COUNT=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" \
    "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 'public';")

log_info "TimescaleDB schema contents:"
log_info "  - Tables: ${TSDB_TABLE_COUNT}"

# Update migration status
update_migration_status "extract_schema" "completed" "Schema dumped and restored successfully for DATABASE ${POSTGRES_DATABASE} (tables: ${PG_TABLE_COUNT})"

log_success "Schema extraction and restoration completed for database: ${TSDB_DATABASE}!"
log_info ""
log_info "Summary:"
log_info "  - Source: ${TSDB_HOST}"
log_info "  - Destination: ${POSTGRES_HOST}"
log_info "  - Schema file: ${SCHEMA_FILE}"
log_info "  - Tables in TSDB: ${TSDB_TABLE_COUNT}"
log_info "  - Tables in PostgreSQL: ${PG_TABLE_COUNT}"
log_info ""
log_warning "Review logs above for any errors or warnings during schema restore"

exit 0
