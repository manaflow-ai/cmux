# Before/after video of the composer-newline bounce under load: after, on the committed head, WebKit, busy 24.
cd webviews
sed -i 's|const page = await browser.newPage({ viewport: { width, height: 560 }, deviceScaleFactor: 1 });|const page = await browser.newPage({ viewport: { width, height: 560 }, deviceScaleFactor: 1, ...(process.env.ANCHOR_VIDEO ? { recordVideo: { dir: process.env.ANCHOR_VIDEO, size: { width, height: 560 } } } : {}) });|' test/transcript-composer-grow-anchor.test.ts
grep -c recordVideo test/transcript-composer-grow-anchor.test.ts
for side in head; do
  if [ $side = base ]; then git apply -R ../.cbj-81320.patch || exit 9; fi
  mkdir -p $FAST_CHECKS_OUT/$side
  ANCHOR_VIDEO=$FAST_CHECKS_OUT/$side ANCHOR_BUSY=24 ANCHOR_ENGINE=webkit CMUX_BROWSER_TESTS=1 bun test test/transcript-composer-grow-anchor.test.ts -t "bottom" > /tmp/v.log 2>&1
  echo "== $side"; grep -E "^ANCHOR|\(pass\)|\(fail\)" /tmp/v.log | cut -c1-220; grep -iE "error|timeout|webkit|launch" /tmp/v.log | head -15 | cut -c1-300
  ls -la $FAST_CHECKS_OUT/$side
done
cp $FAST_CHECKS_OUT/head/*.webm $FAST_CHECKS_OUT/ && ls -la $FAST_CHECKS_OUT
# A failing test run keeps $FAST_CHECKS_OUT as the failed-step artifact (cmux-ci artifact JOB OUT --failed).
CMUX_BROWSER_TESTS=1 bun test test/transcript-composer-grow-anchor.test.ts -t "no-such-test-keeps-the-videos" > /dev/null 2>&1
exit 0
