#!/bin/bash
# after: the chip tests at the PR head; before: the same tests with db645cd's closeOnClick reverted
cd webviews || exit 2
f=src/agent-session/acpmux/machine/MachineChip.test.tsx
echo "== after (PR head)"; bun test "$f" 2>&1 | tail -8; after=${PIPESTATUS[0]}
sed -i "s/closeOnClick={action.id !== \"wake\"}/closeOnClick={true}/" src/agent-session/acpmux/machine/MachineChip.tsx
grep -c "closeOnClick={true}" src/agent-session/acpmux/machine/MachineChip.tsx
echo "== before (Wake closes the menu)"; bun test "$f" -t "Wake machine keeps" 2>&1 | grep -E "fail|pass|Expected|Received|error" | head -8; before=${PIPESTATUS[0]}
echo "after_exit=$after before_exit=$before"
[ "$after" = 0 ] && [ "$before" != 0 ]
