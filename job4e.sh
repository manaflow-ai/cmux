set -o pipefail; cd cmux-tui; echo "on $(uname -r) as $(id -un) python $(command -v python3)"
echo "== after"; cargo test -p acpmux --test durable_agents agent_env:: 2>&1 | grep -vE "^ +(Compiling|Downloaded|Checking|Fresh)|^warning|^ +(\||=|-->|[0-9]+ \|)" | tail -170
echo "== credential tests"; cargo test -p acpmux --test durable_agents credential_restart:: 2>&1 | grep -E -A6 "^test |test result|panicked" | tail -60
git apply -R ../zoe-old.patch && echo reversed
echo "== credential tests, base source"; cargo test -p acpmux --test durable_agents credential_restart:: 2>&1 | grep -E "^test |test result|^error"; echo DONE4E
