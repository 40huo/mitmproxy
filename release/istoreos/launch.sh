#!/bin/sh
set -eu
base=$(CDPATH='' cd "${0%/*}" && pwd)
unset PYTHONPATH PYTHONUSERBASE LD_PRELOAD LD_LIBRARY_PATH
export PYTHONHOME="$base"
exec "$base/lib/ld-musl-aarch64.so.1" --library-path "$base/lib" \
    "$base/python3.14" -B -s -P "$@"
