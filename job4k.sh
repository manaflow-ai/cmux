[ -s zoe-files-changed.txt ] || { echo "NO LIST"; exit 98; }
cd cmux-tui
t() { echo "== $*"; cargo test "$@" 2>&1 | grep -E "^test .*FAILED|^test result|panicked|^error|^    [a-z_:]+$" | grep -vE "0 passed; 0 failed; 0 ignored" | cut -c1-400 | tail -25; }
t -p cmux-process
t -p acpmux --test durable_agents -- agent_env::
t -p acpmux --lib -- hand::exec detached_spawn exe_swap agent::command
t -p cmux-tui-core --lib -- holder_spawn agent_start shell_integration
t -p cmux-tui --test it -- program_resume::
t -p cmux-tui -- credential_env carried_launch chat_start
echo "== clippy"; cargo clippy -p cmux-process -p acpmux -p cmux-tui-core -p cmux-tui --all-targets --message-format=short 2>&1 | grep -E "^error|warning|error" | grep -Ff ../zoe-files-changed.txt | sort -u | head -40; echo "clippy exit ${PIPESTATUS[0]}"
echo DONE4K
