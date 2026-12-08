#!/usr/bin/env bash
# Hand the running PoP back to the other slot's binary without dropping sessions (RFD 0142 M3).
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/upgrade.sh" --rollback
