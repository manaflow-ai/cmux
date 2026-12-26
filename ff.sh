python3 -m unittest -v tests.test_cmux_machine_channel.CloudMachineFinishFirst 2>&1 | tail -12; a=${PIPESTATUS[0]}; echo "FF new $a"
sed -i 's/FINISH_FIRST_SECONDS = 12 \* 3600/FINISH_FIRST_SECONDS = 3 * 3600/' scripts/cmux-next/web-ota-pointer.py
python3 -m unittest tests.test_cmux_machine_channel.CloudMachineFinishFirst 2>&1 | grep -E '^(FAIL|ERROR|Assert|Ran|OK|FAILED)'; echo "FF old limit above"
sed -i 's/FINISH_FIRST_SECONDS = 3 \* 3600/FINISH_FIRST_SECONDS = 12 * 3600/' scripts/cmux-next/web-ota-pointer.py
python3 -m unittest tests.test_cmux_machine_channel 2>&1 | grep -E '^(FAIL|ERROR|Ran|OK|FAILED)'; exit $a
