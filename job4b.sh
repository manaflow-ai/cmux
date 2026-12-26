set -o pipefail; cd cmux-tui; K='FAILED|cmuxs_own|persons_shell|restored_shell|carries_none|credential_env|test result|^error|panicked|-->'
F=crates/cmux-tui-core/src/agent_start_launch.rs; cp $F /tmp/zoe-asl.rs; sed -i 's/if is_agent_start_argv(argv)/if argv.is_empty()/' $F; cmp -s $F /tmp/zoe-asl.rs && echo "SED DID NOTHING"
cargo test -p cmux-tui-core --lib -- an_agent_start_leaves 2>&1 | grep -E "$K" | sed 's/FAILED/RED/;s/^error/err/;s/panicked/stopped/;s/^/BEFORE /'
cp /tmp/zoe-asl.rs $F
echo "== core"; cargo test -p cmux-tui-core --lib -- holder_spawn agent_start_launch shell_integration construct 2>&1 | grep -E "$K"
echo "== tui"; cargo test -p cmux-tui-lib --lib -- credential_env cmux_acp_ local_owner carried_launch startup_env chat_start devices 2>&1 | grep -E "$K"
echo "== restored"; cargo test -p cmux-tui --test it -- program_resume::a_restored_shell program_resume::records_survive 2>&1 | grep -E "^test |$K" | head -30
echo "== clippy"; cargo clippy --no-deps -p cmux-tui-core -p cmux-tui-lib --lib --tests 2>&1 | grep -A4 -E "^(error|warning)" | grep -E -B1 -A3 "agent_start_launch|holder_spawn|credential_env|devices/mod|shell_integration.rs|carried_launch" | head -40; echo DONE4B
