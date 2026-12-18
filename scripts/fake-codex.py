"""A Codex App Server for the daemon's tests. It has no files, model or network."""

import json
import sys


def emit(**frame):
    print(json.dumps(frame), flush=True)


def event(method, **params):
    emit(method=method, params=dict(threadId="thread", **params))


def item(turn, ident, kind, **fields):
    event("item/completed", turnId=turn, item=dict(id=ident, type=kind, **fields))


def end(turn, status):
    event("turn/completed", turn=dict(id=turn, itemsView="summary", items=[], status=status))


thread = dict(id="thread", cwd="/work", name="Saved", updatedAt=123, status=dict(type="notLoaded"))
attached = False
active = None
for line in sys.stdin:
    frame = json.loads(line)
    method = frame.get("method")
    params = frame.get("params", {})
    ident = frame.get("id")

    def reply(**result):
        emit(id=ident, result=result)

    if method == "initialize":
        reply(userAgent="test")
    elif method == "initialized":
        continue
    elif method == "thread/list":
        assert params["currentAccountOnly"]
        reply(data=[thread])
    elif method == "model/list":
        reply(data=[dict(model="test", displayName="Test", isDefault=True)])
    elif method == "thread/turns/list":
        assert params["itemsView"] == "full" and not attached
        if params.get("cursor") == "more":
            reply(data=[dict(id="second", status="interrupted", items=[])])
        else:
            message = dict(type="agentMessage", id="old", text="Saved answer")
            reply(data=[dict(id="first", status="completed", items=[message])], nextCursor="more")
    elif method == "thread/resume":
        assert not attached and params["threadId"] == "thread"
        attached = True
        reply(thread=thread, model="test", sandbox=dict(type="readOnly"))
    elif method == "turn/start":
        assert attached and active is None
        if params["clientUserMessageId"] == "rejected":
            emit(id=ident, error=dict(code=-32602, message="test rejection"))
            continue
        active = params["clientUserMessageId"]
        text = params["input"][0]["text"]
        item(active, "input", "userMessage", content=[dict(type="text", text=text)])
        if active == "one":
            event("item/started", turnId=active, item=dict(
                id="cmd", type="commandExecution", command="pwd", status="inProgress"))
            # Server and client request ids occupy separate namespaces.
            emit(id=ident, method="item/commandExecution/requestApproval",
                 params=dict(threadId="thread", turnId=active, itemId="cmd", command="pwd"))
        reply(turn=dict(id=active))
    elif method is None:
        assert frame["result"] == {"decision": "accept"}
        item(active, "cmd", "commandExecution", command="pwd", aggregatedOutput="/work", status="completed")
    elif method == "turn/steer":
        assert params["expectedTurnId"] == active
        item(active, "steered", "userMessage", content=params["input"])
        reply(turnId=active)
    elif method == "turn/interrupt":
        assert params["turnId"] == active
        end(active, "interrupted")
        active = None
        reply()
    elif method == "thread/compact/start":
        assert attached and active is None
        reply()
        event("turn/started", turn=dict(id="compact"))
        item("compact", "summary", "contextCompaction")
        end("compact", "completed")
    elif method == "thread/unsubscribe":
        assert not active
        attached = False
        reply(status="unsubscribed")
    else:
        emit(id=ident, error=dict(code=-32601, message=method))
