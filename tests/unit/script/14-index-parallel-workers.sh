#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# With --index-cpus, a table's non-partial index builds share the CPUs left
# after one per build as parallel workers, weighted by index size and capped
# by --index-max-workers-per-build and the target's max_parallel_workers.
# The builds with workers are queued first. Each build sets
# max_parallel_maintenance_workers, or resets it when it gets no workers.

TMPDB="pgcopydb_ipw"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-ipw"
LOG="/tmp/pgcopydb-ipw.log"

src() { psql -AtqX -d "${SOURCE_URI}" -c "$1"; }
dst() { psql -AtqX -d "${TARGET_URI}" -c "$1"; }
tgt() { psql -AtqX -d "${PGCOPYDB_TARGET_PGURI}" -c "$1"; }

psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null

psql -q -d "${SOURCE_URI}" > /dev/null <<SQL
create table parent(id bigint primary key, a text, b int, c int);
insert into parent
     select x, md5(x::text), x % 1000, x % 100
       from generate_series(1, 200000) as t(x);
create index parent_a_idx on parent(a);
create index parent_b_idx on parent(b);
create index parent_b_c_idx on parent(b, c);
create index parent_c_partial_idx on parent(c) where c < 10;
SQL

# clone <args...>: clone into a fresh target database, notice log in ${LOG}
clone() {
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null
    dst "create extension if not exists pg_stat_statements" > /dev/null
    dst "select pg_stat_statements_reset()" > /dev/null
    rm -rf "${TMPDIR}"
    pgcopydb clone \
        --source "${SOURCE_URI}" \
        --target "${TARGET_URI}" \
        --dir "${TMPDIR}" \
        --index-jobs 1 \
        --not-consistent \
        --skip-collations \
        --fail-fast \
        --notice \
        "$@" > "${LOG}" 2>&1
}

# workers: "<index> <workers>" per build, in the order they were built
workers() {
    sed -nE 's/.*CREATE (UNIQUE )?INDEX (IF NOT EXISTS )?([^ ]+) ON .*\(([0-9]+) parallel workers?[,)].*$/\3 \4/p' "${LOG}"
}

total() { workers | awk '{ s += $2 } END { print s + 0 }'; }
max() { workers | awk '$2 > m { m = $2 } END { print m + 0 }'; }
of() { workers | awk -v i="$1" '$1 == i { print $2 }'; }

# ordered: no build with workers comes after a build without
ordered() {
    workers | awk '$2 == 0 { z = 1 } $2 > 0 && z { bad = 1 } END { print bad ? "no" : "yes" }'
}

statements() {
    dst "select coalesce(sum(calls), 0) from pg_stat_statements
          where dbid = (select oid from pg_database where datname = current_database())
            and query ~* '^$1 max_parallel_maintenance_workers'"
}

valid() {
    echo "rows: $(dst 'select count(*) from parent')," \
         "valid indexes: $(dst "select count(*) from pg_index where indrelid = 'parent'::regclass and indisvalid")"
}

echo "== budget 8, cap 2"
clone --index-cpus 8 --index-max-workers-per-build 2
echo "builds: $(workers | wc -l), total: $(total), max: $(max)"
echo "largest: $(of parent_a_idx), partial: $(of parent_c_partial_idx)"
echo "workers first: $(ordered)"
echo "set: $(statements SET), reset: $(statements RESET)"
valid

echo "== budget at the build count"
clone --index-cpus 5
echo "builds: $(workers | wc -l), total: $(total)"
echo "set: $(statements SET)"

echo "== default"
clone
echo "builds: $(workers | wc -l), total: $(total)"
echo "set: $(statements SET), reset: $(statements RESET)"
valid

echo "== pool of 1"
tgt "alter system set max_parallel_workers = 1" > /dev/null
tgt "select pg_reload_conf()" > /dev/null
clone --index-cpus 8 --index-max-workers-per-build 2
tgt "alter system reset max_parallel_workers" > /dev/null
tgt "select pg_reload_conf()" > /dev/null
echo "total: $(total), largest: $(of parent_a_idx)"

psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
rm -rf "${TMPDIR}" "${LOG}"
