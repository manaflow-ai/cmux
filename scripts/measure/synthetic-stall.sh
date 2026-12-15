#!/usr/bin/env bash
# Throwaway: prints one line, then stays silent for 90 minutes, then exits 0.
# Exercises the CI controller's silent-step handling. Not for merge.
set -euo pipefail
echo "synthetic-stall: started on $(hostname) at $(date -u +%Y-%m-%dT%H:%M:%SZ); silent for 90 min"
sleep 5400
exit 0
