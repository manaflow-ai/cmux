"""An ACP picker that discovers a provider after session/new, as OpenCode 2.4.3 does."""

import json
import sys
import time

case, calls, model = sys.argv[-3:]
effort_id = 'depth' if case.startswith('effort-depth-') else 'effort'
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
        opts.append({"id": effort_id, "category": "thought_level", "type": "select", "name": "Effort", "currentValue": effort,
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
        if case.startswith("legacy"):
            result.pop("configOptions")
        if case.startswith("interactive"):
            result["configOptions"] = options(base, [base, model])
        if case == "soft" or case.startswith("legacy") or case.startswith("interactive"):
            result["models"] = {"currentModelId": base, "availableModels": [{"modelId": base, "name": base}]}
        send(id=rid, result=result)
    elif method in ("session/set_config_option", "session/set_model"):
        with open(calls, "a") as out:
            out.write(line)
        attempt += 1
        if case == "before":
            advertise()
        if req["params"].get("configId") == effort_id:
            selected = base if case == "effort-reset" else model
            level = "low" if case.endswith("-wrong") else "high"
            send(id=rid, result={"configOptions": options(selected, [base, model], level)})
        elif case == "legacy-wrong":
            send(id=rid, result={"models": {"currentModelId": base}})
        elif case in ("first-wrong", "soft", "interactive-wrong"):
            send(id=rid, result={"configOptions": options(base, [base, model])})
        elif case == "first-empty":
            send(id=rid, result={})
        elif (attempt == 1 and not case.startswith("interactive")) or case == "twice":
            if case == "slow-catalog":
                # Cold picker. The provider refresh races the rejected
                # selection on a slower event loop and lands after 3 s.
                time.sleep(2)
            msg = "account disabled" if case == "denied" else "Invalid params: model not found: " + model
            provider = "foreign" if case == "mismatch" else model.split("/")[0]
            send(id=rid, error={"code": -32602, "message": msg, "data": {"modelId": model, "providerId": provider}})
            if case == "slow-catalog":
                time.sleep(3.6)
            if case != "before":
                advertise()
        elif case in ("late-current", "richer", "interactive-reset", "interactive-richer"):
            selected = base if case in ("late-current", "interactive-reset") else model
            # A pipe write does not guarantee that a notification after the
            # reply is read before the RPC caller resumes. Exercise a stale
            # prior notification and a self-contained final reply here.
            # start_options.rs drives the post-reply interleaving in order.
            ack = {"jsonrpc": "2.0", "id": rid, "result": {"configOptions": options(selected, [base, model, "extra/provider"])}}
            earlier = {"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session, "update": {
                "sessionUpdate": "config_option_update",
                "configOptions": options(model if selected == base else base, [base, model])}}}
            print(json.dumps(earlier) + "\n" + json.dumps(ack), flush=True)
        elif case == "empty":
            send(id=rid, result={})
        else:
            selected = base if case == "wrong" else req["params"]["value"]
            send(id=rid, result={"configOptions": options(selected, [base, model])})
    else:
        send(id=rid, error={"code": -32601, "message": "unexpected method: " + method})
