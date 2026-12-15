import unittest

from passkey_sample import main_stack


class PasskeySampleTest(unittest.TestCase):
    MAIN = "5223 Thread_244974196: Main Thread   DispatchQueue_<multiple>"
    WATCHDOG = "4310 Thread_244977880: cmux-next main-thread watchdog"
    CALL = "    +   ! 5 -[ASCAgentProxy isDeviceConfiguredForPasskeysWithTestOptions:]"

    def test_blocked_main_before_clean_watchdog(self):
        lines = ["    " + self.MAIN, self.CALL, self.WATCHDOG, "    + 1 sleep"]
        self.assertEqual(main_stack(lines), (self.MAIN, True))

    def test_background_probe_does_not_block_main(self):
        main = "3000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)"
        lines = [self.WATCHDOG, main, "    + 2 start", "    2 Thread_3: probe", self.CALL]
        self.assertEqual(main_stack(lines), (main, False))

    def test_missing_or_empty_main_is_inconclusive(self):
        for lines in ([self.WATCHDOG, "    + 1 sleep"], [self.MAIN, self.WATCHDOG, self.CALL]):
            self.assertEqual(main_stack(lines), (None, False))


if __name__ == "__main__":
    unittest.main()
