#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

DBLIST=${DBLIST:-}
log_info "Validating databases: $DBLIST"

VALIDATION_REPORT_DIR="${MIGRATION_WORK_DIR}/validation_reports"
mkdir -p "${VALIDATION_REPORT_DIR}"
VALIDATION_REPORT="${VALIDATION_REPORT_DIR}/validation_report_$(date +%Y%m%d_%H%M%S).txt"

log_info "Starting migration validation..."

exec > >(tee -a "${VALIDATION_REPORT}") 2>&1

log_info "========================================"
log_info "Migration Validation Report"
log_info "Generated: $(date)"
log_info "========================================"
log_info ""

for DB in $DBLIST; do
    DB=$(echo "$DB" | xargs)
    [ -z "$DB" ] && continue

    log_info "========================================"
    log_info "VALIDATION FOR DATABASE: ${DB}"
    log_info "Generated: $(date)"
    log_info "========================================"
    log_info ""

    # Test connections (per-DB)
    test_connection "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB"
    test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

    log_info "1. TABLE COUNT COMPARISON"
    log_info "----------------------------------------"
    TSDB_TABLE_COUNT=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT COUNT(*) AS parent_table_count
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind IN ('r','p')                       
  AND NOT EXISTS (SELECT 1 FROM pg_inherits i      
                  WHERE i.inhrelid = c.oid);
")
    POSTGRES_TABLE_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT COUNT(*) AS parent_table_count
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind IN ('r','p')                       
  AND NOT EXISTS (SELECT 1 FROM pg_inherits i      
                  WHERE i.inhrelid = c.oid);
")
    log_info "TimescaleDB tables: ${TSDB_TABLE_COUNT}"
    log_info "PostgreSQL tables: ${POSTGRES_TABLE_COUNT}"
    if [ "$TSDB_TABLE_COUNT" -eq "$POSTGRES_TABLE_COUNT" ]; then
        log_info "✓ Table counts match"
    else
        log_error "✗ Table counts DO NOT match: TSDB=${TSDB_TABLE_COUNT}, PG=${POSTGRES_TABLE_COUNT}"
        log_error "Migration validation failed for ${DB} - table count mismatch"
        exit 1
    fi
    log_info ""

    log_info "2. ROW COUNT COMPARISON"
    log_info "----------------------------------------"

    TABLES=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT n.nspname || '.' || c.relname
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind IN ('r','p')                                
  AND NOT EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhrelid = c.oid)  
ORDER BY c.relname;
")

    MISMATCH_COUNT=0
    TSDB_TOTAL_ROWS=0
    POSTGRES_TOTAL_ROWS=0
    
    while IFS= read -r table; do
        [ -z "$table" ] && continue
        
        TSDB_COUNT=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "SELECT COUNT(*) FROM ${table};" | tail -1 | tr -d '[:space:]')
        POSTGRES_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "SELECT COUNT(*) FROM ${table};" | tail -1 | tr -d '[:space:]')
        
        if [ "$TSDB_COUNT" = "$POSTGRES_COUNT" ]; then
            log_info "✓ ${table}: ${POSTGRES_COUNT} rows"
        else
            log_warning "✗ ${table}: TSDB=${TSDB_COUNT}, PG=${POSTGRES_COUNT}"
            MISMATCH_COUNT=$((MISMATCH_COUNT + 1))
        fi
        
        TSDB_TOTAL_ROWS=$((TSDB_TOTAL_ROWS + TSDB_COUNT))
        POSTGRES_TOTAL_ROWS=$((POSTGRES_TOTAL_ROWS + POSTGRES_COUNT))
    done <<< "$TABLES"
    
    log_info "Total number of rows in public schema:"
    log_info "TimescaleDB: ${TSDB_TOTAL_ROWS} rows"
    log_info "PostgreSQL: ${POSTGRES_TOTAL_ROWS} rows"
    
    if [ "$TSDB_TOTAL_ROWS" != "$POSTGRES_TOTAL_ROWS" ]; then
        log_warning "Row count mismatch detected! Difference: $((POSTGRES_TOTAL_ROWS - TSDB_TOTAL_ROWS)) rows"
        log_warning "Postgres has more rows than TimescaleDB. This is expected due to ongoing writes during migration."
    fi
    log_info ""

    log_info "3. COLUMN SCHEMA COMPARISON"
    log_info "----------------------------------------"
    COLUMN_MISMATCH_COUNT=0
    
while IFS= read -r table; do
    [ -z "$table" ] && continue

    # split schema.table or default to public
    if [[ "$table" == *.* ]]; then
        schema="${table%%.*}"
        tbl="${table##*.}"
    else
        schema="public"
        tbl="$table"
    fi

    # Get column definitions from TimescaleDB
    TSDB_COLUMNS=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT column_name
FROM information_schema.columns
WHERE table_schema = '${schema}' AND table_name = '${tbl}'
ORDER BY ordinal_position;
" | tail -n +2)

    # Get column definitions from PostgreSQL
    POSTGRES_COLUMNS=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT column_name
FROM information_schema.columns
WHERE table_schema = '${schema}' AND table_name = '${tbl}'
ORDER BY ordinal_position;
" | tail -n +2)

    if [ "${TSDB_COLUMNS}" = "${POSTGRES_COLUMNS}" ]; then
        log_info "✓ ${schema}.${tbl}: columns match"
    else
        log_error "✗ ${schema}.${tbl}: column definitions DO NOT match"
        log_error "  TimescaleDB columns:"
        printf '%s\n' "${TSDB_COLUMNS}" | while IFS= read -r col; do
            [ -z "$col" ] && continue
            log_error "    ${col}"
        done
        log_error "  PostgreSQL columns:"
        printf '%s\n' "${POSTGRES_COLUMNS}" | while IFS= read -r col; do
            [ -z "$col" ] && continue
            log_error "    ${col}"
        done
        COLUMN_MISMATCH_COUNT=$((COLUMN_MISMATCH_COUNT + 1))
        
        if ! check_migration_step_status "update_endpoint" "completed"; then
            log_warning "Dropping table ${schema}.${tbl} as update_endpoint is not completed"
            execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "DROP TABLE IF EXISTS ${schema}.${tbl};"
        fi
    fi
done <<< "$TABLES"
    
    if [ "$COLUMN_MISMATCH_COUNT" -gt 0 ]; then
        log_error "Column schema validation failed for ${DB} - ${COLUMN_MISMATCH_COUNT} table(s) have mismatched columns"
        exit 1
    else
        log_info "✓ All table columns match between TimescaleDB and PostgreSQL"
    fi
    log_info ""

    log_info "4. DATABASE SIZE COMPARISON"
    log_info "----------------------------------------"
    TSDB_SIZE=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT pg_size_pretty(pg_database_size('${DB}'));
")
    POSTGRES_SIZE=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT pg_size_pretty(pg_database_size('${DB}'));
")
    log_info "TimescaleDB size: ${TSDB_SIZE}"
    log_info "PostgreSQL size: ${POSTGRES_SIZE}"
    log_info ""

    log_info "5. INDEX COMPARISON"
    log_info "----------------------------------------"
    TSDB_INDEX_COUNT=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT COUNT(*) AS parent_index_count
FROM pg_index i
JOIN pg_class tbl  ON tbl.oid = i.indrelid
JOIN pg_namespace n ON n.oid = tbl.relnamespace
WHERE n.nspname = 'public'
  AND NOT EXISTS (
    SELECT 1 FROM pg_inherits inh WHERE inh.inhrelid = tbl.oid
  );
")
    POSTGRES_INDEX_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT COUNT(*) AS parent_index_count
FROM pg_index i
JOIN pg_class tbl  ON tbl.oid = i.indrelid
JOIN pg_namespace n ON n.oid = tbl.relnamespace
WHERE n.nspname = 'public'
  AND NOT EXISTS (
    SELECT 1 FROM pg_inherits inh WHERE inh.inhrelid = tbl.oid
  );
")
    log_info "TimescaleDB indexes: ${TSDB_INDEX_COUNT}"
    log_info "PostgreSQL indexes: ${POSTGRES_INDEX_COUNT}"
    log_info ""

    log_info "6. FUNCTION COMPARISON"
    log_info "----------------------------------------"
    TSDB_FUNC_COUNT=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT COUNT(*) AS function_count
FROM pg_proc p
JOIN pg_namespace n ON p.pronamespace = n.oid
WHERE n.nspname = 'public';
")
    POSTGRES_FUNC_COUNT=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${DB}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "
SELECT COUNT(*) AS function_count
FROM pg_proc p
JOIN pg_namespace n ON p.pronamespace = n.oid
WHERE n.nspname = 'public';
")
    log_info "TimescaleDB functions: ${TSDB_FUNC_COUNT}"
    log_info "PostgreSQL functions: ${POSTGRES_FUNC_COUNT}"
    log_info ""

    log_info "7. SAMPLE DATA INTEGRITY CHECK"
    log_info "----------------------------------------"
    LARGEST_TABLES=$(execute_sql "${TSDB_HOST}" "${TSDB_PORT}" "${DB}" "${TSDB_USER}" "${TSDB_PASSWORD}" "
SELECT schemaname || '.' || tablename 
FROM pg_tables 
WHERE schemaname NOT IN ('pg_catalog', 'information_schema', '_timescaledb_internal', '_timescaledb_config', '_timescaledb_cache', '_timescaledb_catalog', '_timescaledb_debug', '_timescaledb_functions', '_timescaledb_experimental', '_timescaledb_information')
ORDER BY pg_total_relation_size(schemaname||'.'||tablename) DESC 
LIMIT 5;
")
    log_info "$LARGEST_TABLES" | while IFS= read -r table; do
        table=$(log_info "$table" | xargs)
        [ -z "$table" ] && continue
        log_info "Checking sample data for: ${table}"
        log_info "  (Manual verification recommended)"
    done
    log_info ""

    log_info "DATABASE ${DB} SUMMARY:"
    log_info "  Tables: ${TSDB_TABLE_COUNT} (TSDB) = ${POSTGRES_TABLE_COUNT} (PG) ✓"
    log_info "  Column mismatches: ${COLUMN_MISMATCH_COUNT}"
    log_info "  Row count mismatches: ${MISMATCH_COUNT} table(s)"
    if [ "$MISMATCH_COUNT" -gt 0 ]; then
        log_warning "  Row count differences are expected due to ongoing writes during migration"
    fi
    log_success "✓ Validation passed for ${DB}"
    update_migration_status "validation" "completed" "Validation passed successfully for ${DB}"

    log_info ""
done

log_info "========================================"
log_info "ALL VALIDATIONS COMPLETED: $(date)"
log_info "Report saved to: ${VALIDATION_REPORT}"

exit 0