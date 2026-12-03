#! /bin/bash

set -x
set -e
set -o pipefail

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#  - PGCOPYDB_TABLE_JOBS
#  - PGCOPYDB_INDEX_JOBS

# make sure source and target databases are ready
pgcopydb ping

#
# Load pagila database on source
#
createdb -h source -U postgres pagila
psql -o /tmp/pagila-schema.out -h source -U postgres -d pagila \
     -1 -f /usr/src/pagila/pagila-schema.sql
psql -o /tmp/pagila-data.out -h source -U postgres -d pagila \
     -1 -f /usr/src/pagila/pagila-data.sql

#
# Load f1db database on source (pg_restore from custom-format dump)
#
createdb -h source -U postgres f1db
pg_restore -h source -U postgres -d f1db --no-owner --no-privileges \
           /usr/src/f1db/f1db.dump

#
# Load chinook database on source (the SQL file creates its own database)
#
psql -h source -U postgres -f /usr/src/chinook/Chinook_PostgreSql.sql

#
# Index builds share --index-cpus per table, capped at the target's
# max_parallel_workers: with a pool of 1 no build may ask for more than 1.
#
psql -d "${PGCOPYDB_TARGET_PGURI}" -c "create extension pg_stat_statements"
psql -d "${PGCOPYDB_TARGET_PGURI}" -c "alter system set max_parallel_workers = 1"
psql -d "${PGCOPYDB_TARGET_PGURI}" -c "select pg_reload_conf()"

#
# Clone all databases from source to target using --all-databases
#
pgcopydb clone --all-databases \
         --notice \
         --skip-collations \
         --skip-large-objects \
         --index-cpus 8 \
         --index-max-workers-per-build 2 \
         --source "${PGCOPYDB_SOURCE_PGURI}" \
         --target "${PGCOPYDB_TARGET_PGURI}" 2>&1 | tee /tmp/clone.log

psql -d "${PGCOPYDB_TARGET_PGURI}" -c "alter system reset max_parallel_workers"
psql -d "${PGCOPYDB_TARGET_PGURI}" -c "select pg_reload_conf()"

grep -q "the target has max_parallel_workers 1" /tmp/clone.log

most=$(sed -nE 's/.*\(([0-9]+) parallel workers?[,)].*$/\1/p' /tmp/clone.log \
           | sort -n | tail -1)
if [ "${most:-0}" -ne 1 ]
then
    echo "expected the largest worker request to be 1, got ${most:-none}"
    exit 1
fi

resets=$(psql -AtX -d "${PGCOPYDB_TARGET_PGURI}" \
              -c "select coalesce(sum(calls), 0) from pg_stat_statements
                   where query ~* '^RESET max_parallel_maintenance_workers'")
if [ "${resets}" -eq 0 ]
then
    echo "expected builds without workers to RESET max_parallel_maintenance_workers"
    exit 1
fi

pgcopydb compare schema \
         --all-databases \
         --source "${PGCOPYDB_SOURCE_PGURI}" \
         --target "${PGCOPYDB_TARGET_PGURI}" \
         --dir "/tmp/pgcopydb"

pgcopydb compare data \
         --all-databases \
         --source "${PGCOPYDB_SOURCE_PGURI}" \
         --target "${PGCOPYDB_TARGET_PGURI}" \
         --dir "/tmp/pgcopydb"

#
# Debug: dump timing tables from per-database catalogs
#
echo "=== Timing table dump ==="
for db in pagila f1db chinook; do
    dbfile="/tmp/pgcopydb/db/${db}/schema/source.db"
    if [ -f "${dbfile}" ]; then
        echo "--- ${db}: timings ---"
        sqlite3 -separator '|' "${dbfile}" \
            "select id, label, duration, count, bytes from timings order by id;"
        echo "--- ${db}: summary count ---"
        sqlite3 "${dbfile}" \
            "select count(*), sum(duration), sum(bytes) from summary where done_time_epoch > 0;"
    else
        echo "--- ${db}: source.db not found at ${dbfile}"
    fi
done
