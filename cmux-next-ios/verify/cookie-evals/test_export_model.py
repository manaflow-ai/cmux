"""The model of the Mac's half the evals use, on the cases site_data_tests.rs runs through the code itself."""
import json, unittest

from export_model import CAP, export

NOW = 1_800_000_000_000


def cookie(name="sid", value="v", domain="app.example.com", **more):
    return {"name": name, "value": value, "domain": domain, "path": "/", "secure": True, "http_only": True, **more}


def run(version="after", **given):
    frame, why = export(version, site="example.com", url="https://app.example.com/", origin="https://app.example.com", now_ms=NOW, **given)
    return (json.loads(frame) if frame else None), why


class ExportModel(unittest.TestCase):
    def test_only_the_site_unexpired(self):
        frame, _ = run(cookies=[cookie(), cookie("old", expires_ms=NOW), cookie("other", domain="notexample.com")])
        self.assertEqual([c["name"] for c in frame["cookies"]], ["sid"])

    def test_partitions(self):
        given = [cookie(value="own", partition="example.com"), cookie(value="real"), cookie(value="embedded", partition="other.test"), cookie("chips", partition="example.com")]
        frame, _ = run(cookies=given)
        self.assertEqual([(c["name"], c["value"]) for c in frame["cookies"]], [("sid", "real"), ("chips", "v")])
        self.assertNotIn("partition", json.dumps(frame))
        self.assertEqual(len(run("before", cookies=given)[0]["cookies"]), 4)

    def test_storage_never_costs_the_cookies(self):
        given = dict(cookies=[cookie()], local=[["cache", "x" * CAP], ["token", "t"]])
        frame, _ = run(**given)
        self.assertEqual((len(frame["cookies"]), frame["local_storage"][0]["items"]), (1, [["token", "t"]]))
        self.assertIsNone(run("before", **given)[0])

    def test_a_moving_page(self):
        given = dict(cookies=[cookie()], page_moved=True)
        self.assertEqual(len(run(**given)[0]["cookies"]), 1)
        self.assertIsNone(run("before", **given)[0])


if __name__ == "__main__":
    unittest.main()
