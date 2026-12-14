cd webviews
CMUX_SEND_STREAM_DUMP=/tmp/dd bun test test/send-stream-motion.test.ts -t "steer: the steady" > /tmp/o6 2>&1
rc=$?
bun scripts/segdump.js /tmp/dd-default-steer.json
exit $rc
