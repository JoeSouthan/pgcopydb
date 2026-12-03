#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# The --index-cpus and --index-max-workers-per-build options, and their
# environment variables, are listed in the clone help and reject bad values.

help=$(pgcopydb clone --help 2>&1)

for opt in --index-cpus --index-max-workers-per-build
do
    if grep -q -- "${opt}" <<< "${help}"
    then
        echo "help lists ${opt}"
    fi
done

# rejected <expected message> <env assignment or empty> <args...>
rejected() {
    local message="$1" env="$2"
    shift 2
    if env ${env} pgcopydb clone \
           --source "${PGCOPYDB_SOURCE_PGURI}" \
           --target "${PGCOPYDB_TARGET_PGURI}" \
           --dir /tmp/pgcopydb-ipw-opts \
           "$@" > /tmp/pgcopydb-ipw-opts.log 2>&1
    then
        echo "accepted: ${env} $*"
    elif grep -q -- "${message}" /tmp/pgcopydb-ipw-opts.log
    then
        echo "rejected: ${env} $*"
    else
        echo "failed otherwise: ${env} $*"
        cat /tmp/pgcopydb-ipw-opts.log
    fi
}

rejected "Failed to parse --index-cpus" "" --index-cpus -1
rejected "Failed to parse --index-max-workers-per-build" "" --index-max-workers-per-build 0
rejected "PGCOPYDB_INDEX_CPUS" "PGCOPYDB_INDEX_CPUS=x"
rejected "PGCOPYDB_INDEX_MAX_WORKERS_PER_BUILD" "PGCOPYDB_INDEX_MAX_WORKERS_PER_BUILD=0"

rm -rf /tmp/pgcopydb-ipw-opts /tmp/pgcopydb-ipw-opts.log
