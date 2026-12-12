#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Recreate hypertables as PostgreSQL partitions
# Simplified logic: Look at TimescaleDB hypertables in the current TSDB_DATABASE
# and generate partition creation commands (positional args). Output files include db name.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "update_endpoint" "completed"; then
    log_info "TimescaleDB endpoint has already been updated for services."
    log_info "This step is expected to be run before endpoint update step."
    exit 0
fi

mkdir -p "${HYPERTABLES_LIST_DIR}"
mkdir -p "${PARTITION_COMMANDS_DIR}"

HYPERTABLES_LIST_FILE="${HYPERTABLES_LIST_DIR}/${TSDB_DATABASE}_hypertables_list.txt"
PARTITION_COMMANDS_FILE="${PARTITION_COMMANDS_DIR}/${TSDB_DATABASE}_partition_commands.sql"
> "${HYPERTABLES_LIST_FILE}"
> "${PARTITION_COMMANDS_FILE}"

log_info "Starting hypertable recreation process for DB: ${TSDB_DATABASE} ..."

# Test connections
test_connection "${TSDB_HOST}" "${TSDB_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" || exit 1
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL" || exit 1

db="${TSDB_DATABASE}"

echo "-- PostgreSQL Partition Creation Commands" >> "${PARTITION_COMMANDS_FILE}"
echo "-- Generated from TimescaleDB hypertables (source DB: ${db})" >> "${PARTITION_COMMANDS_FILE}"
echo "" >> "${PARTITION_COMMANDS_FILE}"

export PGPASSWORD="${TSDB_PASSWORD}"

log_info "Scanning database: ${db} for TimescaleDB hypertables..."

# Ensure the current DB has timescaledb extension
HAS_TIMESCALE=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${db}" "${TSDB_USER}" "${TSDB_PASSWORD}" "SELECT COUNT(*) FROM pg_extension WHERE extname = 'timescaledb';" | tail -1 | tr -d ' ')

if [ "$HAS_TIMESCALE" = "0" ] || [ -z "$HAS_TIMESCALE" ]; then
    log_warning "Skipping ${db} - no TimescaleDB extension"
    update_migration_status "recreate_hypertables" "skipped" "No TimescaleDB in ${db}"
    exit 0
fi

# Query hypertable metadata from current DB and generate outputs
execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${db}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT 
    h.schema_name,
    h.table_name,
    d.column_name,
    d.column_type,
    d.interval_length,
    COALESCE(
        (
            SELECT j.config ->> 'drop_after'
            FROM timescaledb_information.jobs j
            WHERE j.hypertable_name = h.table_name
            AND j.proc_name = 'policy_retention'
            LIMIT 1
        ),
        '2 years'
    ) AS retention_period
FROM _timescaledb_catalog.hypertable h
JOIN _timescaledb_catalog.dimension d 
    ON h.id = d.hypertable_id
ORDER BY h.schema_name, h.table_name;
" | while IFS='|' read -r schema table column col_type interval retention; do

    # Skip empty lines
    [ -z "$table" ] && continue

    schema=$(echo "$schema" | tr -d '[:space:]')
    table=$(echo "$table" | tr -d '[:space:]')
    column=$(echo "$column" | tr -d '[:space:]')
    col_type=$(echo "$col_type" | tr -d '[:space:]')
    interval=$(echo "$interval" | tr -d '[:space:]')
    retention=$(echo "$retention" | tr -d '[:space:]')

    log_info "  Found hypertable: ${schema}.${table} (column: ${column}, type: ${col_type})"

    # Save to list with DB included
    echo "${db}|${schema}|${table}|${column}|${col_type}|${interval}|${retention}" >> "${HYPERTABLES_LIST_FILE}"

    # get MIN() (may be NULL)
    start_time=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${db}" "${TSDB_USER}" "${TSDB_PASSWORD}" "SELECT MIN(${column}) FROM ${schema}.${table};" | xargs)
    start_time_value="${start_time}"

    # For bigint/integer columns, keep epoch ms value
    if [ "${col_type}" = "bigint" ] || [ "${col_type}" = "integer" ]; then
        if [ -z "${start_time}" ]; then
            # No data in table, use current time as epoch ms
            start_time_value=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${db}" "${TSDB_USER}" "${TSDB_PASSWORD}" "SELECT (EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) * 1000)::bigint;" | xargs)
        fi
    fi

    # Generate positional createPartitioningTable command and include DB in comment block
    cat >> "${PARTITION_COMMANDS_FILE}" <<EOSQL
-- DB: ${db}
-- Hypertable: ${schema}.${table} (${column}:${col_type})
EOSQL
    if [ -n "${start_time_value}" ]; then
        if [ "${col_type}" = "bigint" ] || [ "${col_type}" = "integer" ]; then
            # For bigint: convert epoch to timestamp (function will convert back internally)
            # Pass interval as-is for bigint (already in microseconds)
            cat >> "${PARTITION_COMMANDS_FILE}" <<EOSQL
SELECT createPartitioningTable(param_table_name => '${table}', param_column_name => '${column}', retention_period => '${retention}', start_time => to_timestamp(${start_time_value} / 1000.0)::timestamp, p_interval => '${interval}');
EOSQL
        else
            # For timestamp: pass as-is with explicit cast
            # Convert interval from microseconds to days
            interval_period=$(convert_interval_to_period "${interval}")
            cat >> "${PARTITION_COMMANDS_FILE}" <<EOSQL
SELECT createPartitioningTable(param_table_name => '${table}', param_column_name => '${column}', retention_period => '${retention}', start_time => '${start_time_value}'::timestamp, p_interval => '${interval_period}');
EOSQL
        fi
    else
        if [ "${col_type}" = "bigint" ] || [ "${col_type}" = "integer" ]; then
            # For bigint: pass interval as-is
            cat >> "${PARTITION_COMMANDS_FILE}" <<EOSQL
SELECT createPartitioningTable(param_table_name => '${table}', param_column_name => '${column}', retention_period => '${retention}', p_interval => '${interval}');
EOSQL
        else
            # For timestamp: convert interval from microseconds to days
            interval_period=$(convert_interval_to_period "${interval}")
            cat >> "${PARTITION_COMMANDS_FILE}" <<EOSQL
SELECT createPartitioningTable(param_table_name => '${table}', param_column_name => '${column}', retention_period => '${retention}', p_interval => '${interval_period}');
EOSQL
        fi
    fi
done

# Count hypertables found
HYPERTABLE_COUNT=$(wc -l < "${HYPERTABLES_LIST_FILE}" | tr -d '[:space:]')
log_info "Total hypertables found in ${db}: ${HYPERTABLE_COUNT}"

if [ "$HYPERTABLE_COUNT" -eq 0 ]; then
    log_warning "No hypertables found in TimescaleDB (${db})"
    update_migration_status "recreate_hypertables" "skipped" "No hypertables to recreate in ${db}"
    exit 0
fi

# Display hypertables
log_info "Hypertables to recreate (from ${db}):"
cat "${HYPERTABLES_LIST_FILE}" | while IFS='|' read -r dbline schema table column col_type interval retention; do
    log_info "  - ${dbline}.${schema}.${table} (${column}:${col_type})"
done

# Execute partition creation on PostgreSQL
log_info "Creating partitions on PostgreSQL (target DB: ${db})..."

if [ "${DRY_RUN}" = "true" ]; then
    log_warning "DRY_RUN mode - skipping execution"
    log_info "Review generated commands in: ${PARTITION_COMMANDS_FILE}"
else
    log_info "Executing partition creation commands..."
    if execute_sql_file "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${db}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "${PARTITION_COMMANDS_FILE}"; then
        log_success "Partitions created successfully"
        update_migration_status "recreate_hypertables" "completed" "Created ${HYPERTABLE_COUNT} partitioned tables for ${db}"
    else
        log_error "Failed to create partitions"
        update_migration_status "recreate_hypertables" "failed" "Partition creation failed for ${db}"
        exit 1
    fi
fi

# Verify partitions were created
log_info "Verifying partitions for ${db} in PostgreSQL..."

PARTITION_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${db}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT COUNT(*) 
FROM pg_class c
JOIN pg_namespace n ON c.relnamespace = n.oid
WHERE c.relkind = 'r' 
AND c.relispartition = true;
" | tail -1 | tr -d '[:space:]')

log_info "Partitions created in PostgreSQL: ${PARTITION_COUNT}"

# Check partman configuration
PARTMAN_CONFIG_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${db}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT COUNT(*) FROM partman.part_config;
" | tail -1 | tr -d '[:space:]')

log_info "Partman configurations: ${PARTMAN_CONFIG_COUNT}"
log_info "Hypertable count: ${HYPERTABLE_COUNT}"

if [ "$PARTMAN_CONFIG_COUNT" == "$HYPERTABLE_COUNT" ]; then
    log_info "Partman configurations: ${PARTMAN_CONFIG_COUNT}"
else
    log_error "Partman configurations do not match hypertable count"
    update_migration_status "recreate_hypertables" "failed" "Partman configurations do not match hypertable count"
    exit 1
fi

log_success "Hypertable recreation completed!"
log_info "Generated files:"
log_info "  - Hypertables list: ${HYPERTABLES_LIST_FILE}"
log_info "  - Partition commands: ${PARTITION_COMMANDS_FILE}"

exit 0
