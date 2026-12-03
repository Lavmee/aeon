#!/usr/bin/env -S python3 -I
"""Stand-in for the Claude Code CLI in stream-json mode, for testing aeond
and the apps without spending tokens. For every user message it asks permission
to run a Bash command, then reports whether it was allowed. Exits when stdin closes.

A message that starts with "background" (optionally followed by seconds, default 1) leaves a
command running in the background instead: the turn ends at once, and when the command
ends Claude takes a turn of its own, as Claude Code does. With stdin closed it waits for
its background work before it exits.

A message that starts with "orphaned" stands for a resumed session whose last process left a
background command running: as Claude Code does, the stand-in first tells of the command's end
and gives a `result` for a turn it never took, then answers the rest of the message.

A message that starts with "agents" (optionally followed by a count, default 3) asks that many
permissions at once, as parallel agents do, and waits for all of them.

A message that starts with "ask", "plan" or "edit" asks about a call of another kind instead of the
command: questions to answer (`AskUserQuestion`), a plan to approve (`ExitPlanMode`), or an edit
(`Edit`), and the answer tells what came back: the answers, the mode a plan goes on in, the note.

A message that starts with "compacting" (optionally followed by seconds, default 20) first has the
conversation compacted, as Claude Code does when the context is full: its `status` says
`compacting` that long, then nothing, and the rest of the message is answered.

A message that starts with "think" first has it think aloud for a few seconds, its words streamed
as Claude Code's partial events are, then the rest of the message is answered.

Every turn reads the subscription's limits as Claude Code on a subscription does
(`rate_limit_event`): the five-hour window's use grows by 0.4% a turn, kept across runs in
`fake-claude-limits.json` in the temporary folder, and starts over with the window.

With FAKE_PROJECTS_DIR set, it also writes the session's JSONL transcript the way
Claude Code does (`<dir>/<project>/<session>.jsonl`), so `subscribe` sees it live."""
import datetime
import json
import os
import sys
import threading
import time
import uuid

args = sys.argv[1:]
session = None
for flag in ("--session-id", "--resume"):
    if flag in args:
        session = args[args.index(flag) + 1]
assert "--permission-prompt-tool" in args and "stdio" in args, args

log = open(os.environ.get("FAKE_CLAUDE_LOG", os.devnull), "a")
delay = float(os.environ.get("FAKE_CLAUDE_DELAY", "0"))


def transcript_path():
    root = os.environ.get("FAKE_PROJECTS_DIR")
    if not root or not session:
        return None
    for project in os.listdir(root):
        candidate = os.path.join(root, project, session + ".jsonl")
        if os.path.exists(candidate):
            return candidate
    # Like Claude Code, keep folder names within the file system's limit.
    project = os.path.join(root, os.getcwd().replace("/", "-")[-120:])
    os.makedirs(project, exist_ok=True)
    return os.path.join(project, session + ".jsonl")


TRANSCRIPT = transcript_path()


def mode_set(decision):
    """The mode `updatedPermissions` puts the session in, if any."""
    for update in decision.get("updatedPermissions") or []:
        if update.get("type") == "setMode":
            return update.get("mode")
    return None


# Calls a message's first word asks about in place of the command, with what they give back and
# what Claude says after.
OTHER_CALLS = {
    "ask": lambda: ("AskUserQuestion", {"questions": [{
        "question": "Where should the notes go?", "header": "Notes", "multiSelect": False,
        "options": [{"label": "README", "description": "At the end of the README"},
                    {"label": "docs/notes.md", "description": "A file of their own"}]}]}),
    "plan": lambda: ("ExitPlanMode", {"plan": "## Move the notes\n\n1. Read `src/main.rs`.\n"
                                              "2. Move the notes into `docs/notes.md`.\n3. Run the tests."}),
    "edit": lambda: ("Edit", {"file_path": os.path.join(os.getcwd(), "src/main.rs"),
                              "old_string": 'println!("hi");', "new_string": 'println!("hello");'}),
}
INTROS = {"ask": "ask you first", "plan": "plan it first", "edit": "change the greeting"}
OUTPUTS = {
    "AskUserQuestion": lambda given: "User has answered your questions: " + ", ".join(
        f'"{q}"="{a}"' for q, a in given["answers"].items()) + ". You can now continue with the user's answers in mind.",
    "ExitPlanMode": lambda given: "User has approved your plan. You can now start coding.",
    "Edit": lambda given: f"The file {given['file_path']} has been updated successfully.",
}
ANSWERS = {
    "AskUserQuestion": lambda d: ("I'll put the notes where you said: " + "; ".join(d["updatedInput"]["answers"].values()) + "."
                                  if d else "All right, I'll leave the notes where they are."),
    "ExitPlanMode": lambda d: ((f"Going ahead with the plan, in `{mode_set(d)}` mode." if mode_set(d) else "Going ahead with the plan.")
                               if d else "I'll revise the plan."),
    "Edit": lambda d: (("`src/main.rs` now says hello." + (" I'll make the next edits without asking." if mode_set(d) else ""))
                       if d else "All right, I'll leave the file as it is."),
}


def record(kind, content):
    if not TRANSCRIPT:
        return
    entry = {
        "type": kind, "sessionId": session, "cwd": os.getcwd(), "entrypoint": "sdk-cli",
        "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
        "uuid": str(uuid.uuid4()), "message": {"role": kind, "content": content},
    }
    with open(TRANSCRIPT, "a") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")


OUT = threading.Lock()


def out(msg):
    with OUT:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


BACKGROUND = []

LIMITS = os.path.join(os.environ.get("TMPDIR", "/tmp"), "fake-claude-limits.json")
WINDOW = 5 * 3600


def read_limits():
    """The five-hour window's use as a turn's first request finds it, a little more each turn."""
    resets = (int(time.time()) // WINDOW + 1) * WINDOW
    try:
        with open(LIMITS) as f:
            kept = json.load(f)
        used = kept["used"] + 0.004 if kept["resets"] == resets else 0.05
    except (OSError, ValueError, KeyError):
        used = 0.05
    # Whole or not at all: stand-ins running at once read it too.
    fresh = f"{LIMITS}.{os.getpid()}"
    with open(fresh, "w") as f:
        json.dump({"resets": resets, "used": used}, f)
    os.replace(fresh, LIMITS)
    out({"type": "rate_limit_event", "session_id": session, "rate_limit_info": {
        "status": "allowed", "unifiedWindows": {"five_hour": {"utilization": round(used, 4), "resetsAt": resets}}}})


def result(answer, started, turns):
    """A turn's end as Claude Code gives it; the cost is the session's, at the API's prices."""
    out({"type": "result", "subtype": "success", "is_error": False, "session_id": session, "result": answer,
         "num_turns": turns, "duration_ms": int((time.time() - started) * 1000), "total_cost_usd": 0.0123})


def think(text):
    """Thinks aloud ahead of the turn, streamed as Claude Code streams it; the rest of the text."""
    words = ["Let me look at what changed first.", " The status of the repository says it.",
             " Then I can answer."]
    out({"type": "stream_event", "session_id": session, "parent_tool_use_id": None,
         "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}}})
    for piece in words:
        time.sleep(1)
        out({"type": "stream_event", "session_id": session, "parent_tool_use_id": None,
             "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": piece}}})
    out({"type": "stream_event", "session_id": session, "parent_tool_use_id": None,
         "event": {"type": "content_block_stop", "index": 0}})
    block = [{"type": "thinking", "thinking": "".join(words), "signature": "fake"}]
    record("assistant", block)
    out({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "message": {"role": "assistant", "content": block}})
    return text[len("think"):].strip()


def in_background(text, started_at):
    """Starts a background command; its end comes later, with a turn of Claude's own."""
    rest = text[len("background"):].strip()
    seconds = float(rest.split()[0]) if rest and rest.split()[0].replace(".", "", 1).isdigit() else 1.0
    tool_id = "toolu_" + uuid.uuid4().hex[:8]
    task_id = "b" + uuid.uuid4().hex[:8]
    content = [
        {"type": "text", "text": "I'll run the check in the background."},
        {"type": "tool_use", "id": tool_id, "name": "Bash",
         "input": {"command": "sleep 1", "description": "Wait in the background", "run_in_background": True}},
    ]
    record("assistant", content)
    out({"type": "assistant", "session_id": session, "message": {"role": "assistant", "content": content}})
    out({"type": "system", "subtype": "task_started", "task_id": task_id, "tool_use_id": tool_id,
         "description": "Wait in the background", "is_backgrounded": True, "session_id": session})
    started = [{"type": "tool_result", "tool_use_id": tool_id,
                "content": f"Command running in background with ID: {task_id}."}]
    record("user", started)
    out({"type": "user", "session_id": session, "message": {"role": "user", "content": started}})
    answer = "Watching it in the background."
    record("assistant", [{"type": "text", "text": answer}])
    out({"type": "assistant", "session_id": session, "message": {"role": "assistant", "content": [{"type": "text", "text": answer}]}})
    result(answer, started_at, 2)

    def finish():
        # Claude Code says that it is there while it waits on the work.
        time.sleep(seconds / 2)
        out({"type": "keep_alive"})
        time.sleep(seconds / 2)
        out({"type": "system", "subtype": "task_notification", "task_id": task_id, "tool_use_id": tool_id,
             "status": "completed", "summary": "Background command completed", "output_file": "", "session_id": session})
        said = "The background check finished."
        record("assistant", [{"type": "text", "text": said}])
        out({"type": "assistant", "session_id": session, "message": {"role": "assistant", "content": [{"type": "text", "text": said}]}})
        result(said, time.time(), 1)

    thread = threading.Thread(target=finish)
    thread.start()
    BACKGROUND.append(thread)


def compacting(text):
    """Compacts the conversation ahead of the turn, as Claude Code tells it; the rest of the text."""
    words = text[len("compacting"):].split()
    seconds = 20.0
    if words and words[0].replace(".", "", 1).isdigit():
        seconds = float(words.pop(0))
    out({"type": "system", "subtype": "status", "status": "compacting", "session_id": session, "uuid": str(uuid.uuid4())})
    time.sleep(seconds)
    out({"type": "system", "subtype": "compact_boundary", "session_id": session, "uuid": str(uuid.uuid4()),
         "compact_metadata": {"trigger": "auto", "pre_tokens": 150000}})
    out({"type": "system", "subtype": "status", "status": None, "session_id": session, "uuid": str(uuid.uuid4())})
    return " ".join(words)


def orphaned():
    """The end of a command the session's last process left running, as Claude Code tells it on
    resuming the session: its notification is only recorded, yet a `result` follows."""
    out({"type": "system", "subtype": "task_notification", "task_id": "b" + uuid.uuid4().hex[:8],
         "tool_use_id": "toolu_" + uuid.uuid4().hex[:8], "status": "stopped",
         "summary": "Background shell command didn't finish before the previous session ended", "output_file": "",
         "session_id": session})
    out({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "duration_ms": 117,
         "duration_api_ms": 0, "stop_reason": None, "origin": {"kind": "task-notification"}, "session_id": session})


def read():
    line = sys.stdin.readline()
    if not line:
        return None
    log.write(line)
    log.flush()
    return json.loads(line)


LEVELS = ["low", "medium", "high", "xhigh", "max"]
MODELS = [
    {"value": "default", "resolvedModel": "fake-large", "displayName": "Default (recommended)", "description": "Fake Large · For tests",
     "supportsEffort": True, "supportedEffortLevels": LEVELS, "supportsFastMode": True},
    {"value": "large", "resolvedModel": "fake-large", "displayName": "Fake Large", "description": "For tests",
     "supportsEffort": True, "supportedEffortLevels": LEVELS, "supportsFastMode": True},
    {"value": "fake-small-1", "displayName": "Fake Small 1", "description": "An older one"},
]
current_model = "default"

out({"type": "system", "subtype": "init", "session_id": session, "cwd": os.getcwd(), "model": "fake", "argv": args})
while True:
    msg = read()
    if msg is None:
        break
    if msg.get("type") == "control_request":
        request = msg.get("request", {})
        response = {}
        if request.get("subtype") == "initialize":
            response["models"] = MODELS
        elif request.get("subtype") == "set_model":
            current_model = request.get("model") or "default"
            response["model"] = current_model
        elif request.get("subtype") == "get_settings":
            # The large model runs at medium unless told otherwise; the small one has no effort.
            effort = None if current_model == "fake-small-1" else "medium"
            response = {"effective": {}, "sources": [], "applied": {"model": current_model, "effort": effort}}
        out({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": response}})
        continue
    if msg.get("type") != "user":
        continue
    text = msg["message"]["content"]
    started_at = time.time()
    record("user", text)
    if text.startswith("orphaned"):
        orphaned()
        text = text[len("orphaned"):].strip()
    if text.startswith("compacting"):
        text = compacting(text)
    read_limits()
    if text.startswith("think"):
        text = think(text)
    if text.startswith("background"):
        in_background(text, started_at)
        continue
    count = 1
    if text.startswith("agents"):
        words = text.split()
        count = int(words[1]) if len(words) > 1 and words[1].isdigit() else 3
    time.sleep(delay)
    first = (text.split() or [""])[0]
    asks = []
    for part in range(count):
        if count == 1 and first in OTHER_CALLS:
            name, tool_input = OTHER_CALLS[first]()
        else:
            name = "Bash"
            tool_input = ({"command": "git status --short", "description": "Show changed files"} if count == 1 else
                          {"command": f"swift test --filter Part{part + 1}", "description": f"Run part {part + 1} of the tests"})
        asks.append(("toolu_" + uuid.uuid4().hex[:8], "perm-" + uuid.uuid4().hex[:8], tool_input, name))
    intro = (f"I'll {INTROS.get(first, 'see what changed in the repository')}, to answer “{text}”." if count == 1
             else f"I'll run the {count} parts of the tests at once, each in its own agent.")
    content = [{"type": "text", "text": intro}] + [
        {"type": "tool_use", "id": tool_id, "name": name, "input": tool_input} for tool_id, _, tool_input, name in asks]
    record("assistant", content)
    out({"type": "assistant", "session_id": session, "message": {"role": "assistant", "content": content}})
    for tool_id, rid, tool_input, name in asks:
        request = {"subtype": "can_use_tool", "tool_name": name, "input": tool_input, "tool_use_id": tool_id}
        if "description" in tool_input:
            request["description"] = tool_input["description"]
        out({"type": "control_request", "request_id": rid, "request": request})
    # Wait for every decision, in any order; other lines (e.g. more user messages) are ignored here.
    decisions = {}
    while len(decisions) < count:
        reply = read()
        if reply is None:
            sys.exit(3)
        if reply.get("type") == "control_response" and reply["response"]["request_id"] in [a[1] for a in asks]:
            decisions[reply["response"]["request_id"]] = reply["response"]["response"]
    results = []
    for tool_id, rid, tool_input, name in asks:
        decision = decisions[rid]
        allowed = decision.get("behavior") == "allow"
        given = decision.get("updatedInput")
        if allowed and name == "AskUserQuestion":
            assert given["questions"] == tool_input["questions"], decision
        elif allowed:
            assert given == tool_input, decision
        # A denied call has no output of its own, and Claude Code sends no input with a denial.
        if not allowed:
            output = "Permission denied: " + decision.get("message", "")
        elif name == "Bash":
            output = " M src/main.rs\n?? notes.md" if count == 1 else "All tests passed."
        else:
            output = OUTPUTS[name](given)
        results.append({"type": "tool_result", "tool_use_id": tool_id, "content": output, "is_error": not allowed})
    record("user", results)
    out({"type": "user", "session_id": session, "message": {"role": "user", "content": results}})
    time.sleep(delay)
    allowed = sum(not r["is_error"] for r in results)
    if count == 1 and asks[0][3] != "Bash":
        decision = decisions[asks[0][1]]
        answer = ANSWERS[asks[0][3]](decision if allowed else None)
    elif count == 1:
        answer = ("**src/main.rs** changed, and there is a new file, `notes.md`." if allowed
                  else "All right, I won't run the command.")
    else:
        answer = f"{allowed} of {count} parts of the tests ran, and they passed."
    record("assistant", [{"type": "text", "text": answer}])
    out({"type": "assistant", "session_id": session, "message": {"role": "assistant", "content": [{"type": "text", "text": answer}]}})
    result(answer, started_at, 2)

# Like Claude Code, its work in the background is waited for, and answered, before it exits.
for thread in BACKGROUND:
    thread.join()
