"""A Codex App Server for the daemon's tests. It has no model or network."""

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
external = sys.argv[1] if len(sys.argv) > 1 else None
if external:
    thread["id"] = external
pins = ["second"]
pinned = "01984de2-8f74-7c91-a3b2-5c5e937cf318"
queue = []
finished = False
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
        if external:
            assert params["capabilities"]["experimentalApi"]
        reply(userAgent="test")
    elif method == "initialized":
        continue
    elif method == "threadSection/list":
        reply(data=[dict(id="custom", name="Pinned"), dict(id=pinned, name="Pinned")])
    elif method == "thread/list":
        assert params["currentAccountOnly"]
        if external:
            reply(data=[] if "sectionId" in params else [thread])
            continue
        ids = params.get("includedThreadIds", ["thread", "second", "other"])
        if "sectionId" in params:
            assert params["sectionId"] == pinned and params["sortKey"] == "section_position"
            ids = pins
        reply(data=[dict(thread, id=i, section=dict(id=pinned) if i in pins else None) for i in ids])
    elif method == "thread/section/move":
        t, before = params["threadId"], params["beforeThreadId"]
        assert t in ("thread", "second")
        if t in pins:
            pins.remove(t)
        if params["sectionId"] is not None:
            assert params["sectionId"] == pinned
            pins.insert(pins.index(before) if before else len(pins), t)
        reply()
    elif method == "model/list":
        reply(data=[dict(model="test", displayName="Test", isDefault=True)])
    elif method == "hooks/list":
        hooks = [dict(pluginId="aeon@aeon-local", eventName=event, enabled=True,
                      trustStatus="trusted", handlerType="command")
                 for event in ("preToolUse", "postToolUse", "stop")]
        reply(data=[dict(hooks=hooks if "--hooks" in sys.argv else [])])
    elif external:
        assert params["threadId"] == external
        if method == "thread/turns/list":
            # A reader on private pipes sees this even while the writer is running.
            text = dict(type="text", text="Started on Mac")
            user = dict(type="userMessage", id="u", content=[text])
            reply(data=[dict(id="live", status="interrupted", startedAt=123,
                             completedAt=124 if finished else None, items=[user])])
        elif method == "thread/queue/list":
            reply(data=[dict(id="other", clientUserMessageId="mac", input=[]), *queue])
        elif method == "thread/queue/add":
            assert not queue
            queue.append(dict(id="queue-id", input=params["input"], clientUserMessageId=params["clientUserMessageId"]))
            reply(queuedSubmission=queue[0])
        elif method == "thread/queue/update":
            assert params["queuedSubmissionId"] == queue[0]["id"]
            queue[0]["input"] = params["input"]
            reply(queuedSubmission=queue[0])
        elif method == "thread/queue/delete":
            assert params["queuedSubmissionId"] == queue.pop()["id"]
            finished = "--hooks" not in sys.argv
            reply(deleted=True)
        else:
            raise AssertionError(method)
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
