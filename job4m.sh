cd cmux-tui
echo "== lib"; cargo test -p acpmux --lib -- agent::command agent::foreign_login hub::pool::auth 2>&1 | grep -E "a_plan_token|FAILED|^test result|panicked|^error" | cut -c1-300 | tail -30
echo "== process"; cargo test -p cmux-process 2>&1 | grep -E "FAILED|^test result|panicked|^error" | cut -c1-300 | tail -20
echo "== agents"; cargo test -p acpmux --test durable_agents -- agent_env:: 2>&1 | grep -E "^test |panicked|^error" | cut -c1-300 | tail -30
echo "== clippy"; cargo clippy -p cmux-process -p acpmux --all-targets --message-format=short > /tmp/cl.txt 2>&1; echo "clippy exit $?"; tail -3 /tmp/cl.txt | cut -c1-200; grep -E "agent_env|command_tests" /tmp/cl.txt | head
echo DONE4M
