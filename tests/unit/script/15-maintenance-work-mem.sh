#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# --maintenance-work-mem sets maintenance_work_mem for every target session in
# place of the default 1 GB. It is per process: an index build that gets N
# parallel workers sets N + 1 times the value, so the leader and each worker
# keep the full amount, and the next build on the connection sets it back.

TMPDB="pgcopydb_mwm"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-mwm"
LOG="/tmp/pgcopydb-mwm.log"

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

# mwm <value>: calls of SET maintenance_work_mem TO '<value>' on the target
mwm() {
    dst "select coalesce(sum(calls), 0) from pg_stat_statements
          where dbid = (select oid from pg_database where datname = current_database())
            and query = 'SET maintenance_work_mem TO ''$1'''"
}

# builds <n>: builds that got <n> parallel workers
builds() {
    grep -cE "\(${1} parallel workers?, maintenance_work_mem [^)]+\)$" "${LOG}" || true
}

atleast1() { [ "$1" -gt 0 ] && echo yes || echo no; }

echo "== 64MB, budget 8, cap 2"
clone --maintenance-work-mem 64MB --index-cpus 8 --index-max-workers-per-build 2
echo "builds with 2 workers: $(builds 2), with 1: $(builds 1)"
echo "set 192 MB: $(mwm '196608 kB'), set 128 MB: $(mwm '131072 kB')"
echo "set 64 MB: $(atleast1 "$(mwm '65536 kB')"), set 1 GB: $(mwm '1048576 kB')"

echo "== default"
clone
echo "set 1 GB: $(atleast1 "$(mwm '1048576 kB')"), set 64 MB: $(mwm '65536 kB')"

psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
rm -rf "${TMPDIR}" "${LOG}"
