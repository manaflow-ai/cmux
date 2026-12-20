"""An ACP picker that discovers a provider after session/new, as OpenCode 2.4.3 does."""

import json
import sys

case, calls, model = sys.argv[1:]
base = "origin/current"
session = "late"
attempt = 0


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def options(selected, ids):
    return [{"id": "model", "name": "Model", "type": "select", "currentValue": selected,
             "options": [{"group": "cloud", "name": "Cloud",
                          "options": [{"value": item, "name": item} for item in ids]}]}]


def advertise():
    ids = [base, "other/provider" if case == "different" else model]
    send(method="session/update", params={"sessionId": "foreign" if case == "foreign" else session, "update": {
        "sessionUpdate": "config_option_update", "configOptions": options(base, ids)}})


for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    method = req["method"]
    rid = req["id"]
    if method == "initialize":
        send(id=rid, result={"protocolVersion": 1, "agentCapabilities": {}})
    elif method == "session/new":
        send(id=rid, result={"sessionId": session, "configOptions": options(base, [base])})
    elif method == "session/set_config_option":
        with open(calls, "a") as out:
            out.write(line)
        attempt += 1
        if case == "before":
            advertise()
        if attempt == 1 or case == "twice":
            msg = "account disabled" if case == "denied" else "Invalid params: model not found: " + model
            provider = "foreign" if case == "mismatch" else model.split("/")[0]
            send(id=rid, error={"code": -32602, "message": msg, "data": {"modelId": model, "providerId": provider}})
            if case != "before":
                advertise()
        elif case == "empty":
            send(id=rid, result={})
        else:
            selected = base if case == "wrong" else req["params"]["value"]
            send(id=rid, result={"configOptions": options(selected, [base, model])})
    else:
        send(id=rid, error={"code": -32601, "message": "unexpected method: " + method})
