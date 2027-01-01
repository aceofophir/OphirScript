#!/bin/sh
set -e
cd "$(dirname "$0")"
./build.sh
for f in tests/language.oph tests/stdlib.oph tests/async.oph tests/net.oph tests/server.oph tests/cluster.oph; do bin/ophir "$f"; done
