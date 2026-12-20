"""An ACP picker that discovers a provider after session/new, as OpenCode 2.4.3 does."""

import json
import sys

case, calls, model = sys.argv[1:]
base = "origin/current"
session = "late"
attempt = 0


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def options(selected, ids, effort="low"):
    opts = [{"id": "model", "name": "Model", "type": "select", "currentValue": selected,
             "options": [{"group": "cloud", "name": "Cloud",
                          "options": [{"value": item, "name": item} for item in ids]}]}]
    if case.startswith("effort"):
        opts.append({"id": "effort", "type": "select", "name": "Effort", "currentValue": effort,
                     "options": [{"value": item, "name": item} for item in ("high", "low")]})
    return opts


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
        result = {"sessionId": session, "configOptions": options(base, [base])}
        if case == "legacy":
            result.pop("configOptions")
        if case.startswith("interactive"):
            result["configOptions"] = options(base, [base, model])
        if case == "soft" or case == "legacy" or case.startswith("interactive"):
            result["models"] = {"currentModelId": base, "availableModels": [{"modelId": base, "name": base}]}
        send(id=rid, result=result)
    elif method in ("session/set_config_option", "session/set_model"):
        with open(calls, "a") as out:
            out.write(line)
        attempt += 1
        if case == "before":
            advertise()
        if req["params"].get("configId") == "effort":
            selected = base if case == "effort-reset" else model
            level = "low" if case == "effort-wrong" else "high"
            send(id=rid, result={"configOptions": options(selected, [base, model], level)})
        elif case in ("first-wrong", "soft", "interactive-wrong"):
            send(id=rid, result={"configOptions": options(base, [base, model])})
        elif case == "first-empty":
            send(id=rid, result={})
        elif (attempt == 1 and not case.startswith("interactive")) or case == "twice":
            msg = "account disabled" if case == "denied" else "Invalid params: model not found: " + model
            provider = "foreign" if case == "mismatch" else model.split("/")[0]
            send(id=rid, error={"code": -32602, "message": msg, "data": {"modelId": model, "providerId": provider}})
            if case != "before":
                advertise()
        elif case in ("late-current", "richer", "interactive-reset", "interactive-richer"):
            selected = base if case in ("late-current", "interactive-reset") else model
            # One write puts both lines on the pipe, in this order.
            ack = {"jsonrpc": "2.0", "id": rid, "result": {"configOptions": options(model, [base, model])}}
            newer = {"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session, "update": {
                "sessionUpdate": "config_option_update",
                "configOptions": options(selected, [base, model, "extra/provider"])}}}
            print(json.dumps(ack) + "\n" + json.dumps(newer), flush=True)
        elif case == "empty":
            send(id=rid, result={})
        else:
            selected = base if case == "wrong" else req["params"]["value"]
            send(id=rid, result={"configOptions": options(selected, [base, model])})
    else:
        send(id=rid, error={"code": -32601, "message": "unexpected method: " + method})
