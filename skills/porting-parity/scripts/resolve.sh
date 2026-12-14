#!/usr/bin/env sh
# Prints the absolute path to a verified release binary.
set -eu
if ! command -v ruby >/dev/null 2>&1; then
  echo "porting resolver: Ruby 2.6 or later is required (https://www.ruby-lang.org)" >&2
  exit 1
fi
exec ruby "$(dirname "$0")/resolve.rb" "$@"
