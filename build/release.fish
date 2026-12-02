#!/usr/bin/env fish
# Compatibility entry point; the Bash script owns the signed release workflow.
set -l root (path resolve (status filename) | path dirname | path dirname)
exec "$root/scripts/release.sh" $argv
