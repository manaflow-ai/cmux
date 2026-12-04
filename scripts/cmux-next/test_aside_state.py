import os, sys, tempfile, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import aside_state  # noqa: E402


class AsideState(unittest.TestCase):
    def test_keeps_newest_two_and_other_tags(self):
        d = tempfile.mkdtemp()
        s = os.path.join(d, "tag")
        for e in range(1, 6):
            os.makedirs(f"{s}.old-{1000000000 + e}")
        os.makedirs(s)
        os.makedirs(os.path.join(d, "tag2.old-1"))
        os.makedirs(os.path.join(d, "tag.bench-prev"))
        new = aside_state.move_aside(s, keep=2)
        left = sorted(os.listdir(d))
        self.assertIn(os.path.basename(new), left)
        self.assertIn("tag.old-1000000005", left)
        self.assertNotIn("tag.old-1000000004", left)
        self.assertIn("tag2.old-1", left)
        self.assertIn("tag.bench-prev", left)
        self.assertEqual(len([n for n in left if n.startswith("tag.old-")]), 2)


if __name__ == "__main__":
    unittest.main()
