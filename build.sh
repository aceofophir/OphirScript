#!/bin/sh
# Build the interpreter into ./bin/ophir (needs Nim 2.x and a C compiler)
set -e
cd "$(dirname "$0")"
nim c -d:release --mm:orc --threads:off --hints:off -d:nimNoLentIterators -o:bin/ophir src/ophirscript.nim
