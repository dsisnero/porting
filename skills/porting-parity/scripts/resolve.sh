#!/usr/bin/env sh
# Prints the absolute path to a verified release binary.
set -eu
exec python3 "$(dirname "$0")/resolve.py"
