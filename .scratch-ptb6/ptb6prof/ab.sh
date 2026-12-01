set -u
cd /mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim
export PATH=$HOME/.bun/bin:$PATH SIMROOT=$PWD/webviews
for round in 1 2 3; do
  for arm in before after; do
    [ $arm = after ] && git apply /tmp/ptb6prof/fix.patch
    echo "== round $round $arm"; (cd webviews && timeout 300 bun /tmp/ptb6prof/step-cost.ts 850 4000 2>&1 | tail -2)
    [ $arm = after ] && git apply -R /tmp/ptb6prof/fix.patch
  done
done
git status --short
echo AB-DONE
