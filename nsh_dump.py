import sys, unittest, importlib.util, os
sys.path.insert(0, "tests"); sys.path.insert(0, "scripts/ci")
for name in ("test_ci_expression_scans", "test_ci_noclobber_sweep"):
    spec = importlib.util.spec_from_file_location(name, f"tests/{name}.py"); m = importlib.util.module_from_spec(spec)
    sys.modules[name] = m; spec.loader.exec_module(m)
    for cls in [v for v in vars(m).values() if isinstance(v, type) and issubclass(v, unittest.TestCase)]:
        cls.maxDiff = None
    suite = unittest.defaultTestLoader.loadTestsFromModule(m)
    r = unittest.TextTestRunner(stream=sys.stdout, verbosity=0).run(suite)
