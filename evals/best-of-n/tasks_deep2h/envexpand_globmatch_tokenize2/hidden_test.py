import importlib.util, pathlib

_here = pathlib.Path(__file__).resolve().parent
for _m in ('envexpand', 'globmatch', 'tokenize2'):
    _spec = importlib.util.spec_from_file_location("hidden_" + _m, _here / ("hidden_" + _m + ".py"))
    _mod = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_mod)
    for _k in dir(_mod):
        if _k.startswith("test_"):
            globals()["test_" + _m + "__" + _k[5:]] = getattr(_mod, _k)
