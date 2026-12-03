#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# The source catalog records each index's on-disk size and whether it is a
# partial index, and a catalog written by an older pgcopydb, without those
# columns, is upgraded in place.

TMPDB="pgcopydb_ipw_cat"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-ipw-cat"
CATALOG="${TMPDIR}/schema/source.db"

rm -rf "${TMPDIR}"
for uri in "${PGCOPYDB_SOURCE_PGURI}" "${PGCOPYDB_TARGET_PGURI}"
do
    psql -q -d "${uri}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
    psql -q -d "${uri}" -c "CREATE DATABASE ${TMPDB}" > /dev/null
done

psql -q -d "${SOURCE_URI}" > /dev/null <<SQL
create table parent(id bigint primary key, a text, b int, c int);
insert into parent
     select x, md5(x::text), x % 1000, x % 100
       from generate_series(1, 200000) as t(x);
create index parent_a_idx on parent(a);
create index parent_b_idx on parent(b);
create index parent_c_partial_idx on parent(c) where c < 10;
SQL

q() { sqlite3 -init /dev/null -batch -noheader -list "${CATALOG}" "$1"; }

pgcopydb clone \
    --source "${SOURCE_URI}" \
    --target "${TARGET_URI}" \
    --dir "${TMPDIR}" \
    --not-consistent \
    --skip-collations \
    --fail-fast > /dev/null 2>&1

echo "partial: $(q "select ispartial from s_index where relname = 'parent_c_partial_idx'")"
echo "non-partial: $(q "select count(*) from s_index where ispartial = 0")"
echo "with size: $(q "select count(*) from s_index where bytes > 0")"

# a catalog written by an older pgcopydb has neither column
q "alter table s_index drop column bytes"
q "alter table s_index drop column ispartial"

# opening the catalog upgrades it
pgcopydb list indexes \
    --source "${SOURCE_URI}" \
    --dir "${TMPDIR}" > /dev/null 2>&1

echo "upgraded: $(q "select count(*) from pragma_table_info('s_index') where name in ('bytes', 'ispartial')")"

for uri in "${PGCOPYDB_SOURCE_PGURI}" "${PGCOPYDB_TARGET_PGURI}"
do
    psql -q -d "${uri}" -c "DROP DATABASE ${TMPDB}" > /dev/null
done
rm -rf "${TMPDIR}"
