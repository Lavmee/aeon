import Foundation
import Testing
@testable import AeonCore

struct ProtocolTests {
    @Test func encodesRequestsLikeTheRustSide() throws {
        let json = String(decoding: try JSONEncoder().encode(Request.subscribe(sessionId: "s", fromLine: nil, tail: 50)), as: UTF8.self)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["type"] as? String == "subscribe")
        #expect(object["session_id"] as? String == "s")
        #expect(object["tail"] as? Int == 50)
        #expect(object["from_line"] == nil)

        let run = try JSONEncoder().encode(Request.run(RunRequest(sessionId: "s", prompt: "hi", permissionMode: "acceptEdits")))
        let runObject = try #require(try JSONSerialization.jsonObject(with: run) as? [String: Any])
        #expect(runObject["permission_mode"] as? String == "acceptEdits")
        #expect(runObject["thinking"] == nil)
        #expect(runObject["rejoins"] as? Bool == true)
        #expect(runObject["events"] as? Bool == true, "the app reads the run's events, not Claude's own messages")

        let thinking = try JSONEncoder().encode(Request.run(RunRequest(sessionId: "s", prompt: "hi", thinking: false)))
        let thinkingObject = try #require(try JSONSerialization.jsonObject(with: thinking) as? [String: Any])
        #expect(thinkingObject["thinking"] as? Bool == false)
    }

    @Test func aWindowWatchesOnlyWhenItSaysSo() throws {
        // A phone's subscription says nothing and watches, as before the flag.
        let phone = try JSONEncoder().encode(Request.subscribe(sessionId: "s", fromLine: nil, tail: 50))
        let phoneObject = try #require(try JSONSerialization.jsonObject(with: phone) as? [String: Any])
        #expect(phoneObject["watch"] == nil)
        let window = try JSONEncoder().encode(Request.subscribe(sessionId: "s", fromLine: nil, tail: 50, watch: false))
        let windowObject = try #require(try JSONSerialization.jsonObject(with: window) as? [String: Any])
        #expect(windowObject["watch"] as? Bool == false)
        let toggle = String(decoding: try JSONEncoder().encode(SubscribeInput.watch(true)), as: UTF8.self)
        let toggleObject = try #require(try JSONSerialization.jsonObject(with: Data(toggle.utf8)) as? [String: Any])
        #expect(toggleObject["type"] as? String == "watch")
        #expect(toggleObject["on"] as? Bool == true)
    }

    @Test func followsDecisionsAcrossSessions() throws {
        let watch = try JSONEncoder().encode(Request.watchSessions(limit: 50, decisions: true))
        let watchObject = try #require(try JSONSerialization.jsonObject(with: watch) as? [String: Any])
        #expect(watchObject["decisions"] as? Bool == true)
        // A phone's list asks as before.
        let phone = try JSONEncoder().encode(Request.watchSessions(limit: 50))
        #expect((try JSONSerialization.jsonObject(with: phone) as? [String: Any])?["decisions"] == nil)

        let frame = #"{"type":"decisions","waiting":[{"session_id":"s","request_id":"r1","tool_name":"Bash","input":{"command":"ls"},"ask":{"kind":"permission","offers":[{"type":"allow"},{"type":"deny","note":true},{"type":"allow_always","scope":"edits"},{"type":"allow_with_budget"}]},"title":"Fix CI","held_by":"run","asked_at_ms":2000},{"session_id":"t","request_id":"r1","tool_name":"Edit","input":{},"agent":"dsh","held_by":"tomorrow","asked_at_ms":3000}],"settled":[{"session_id":"u","request_id":"r9"}]}"#
        guard case .decisions(let waiting, let settled) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("decisions"); return
        }
        #expect(waiting.map(\.request.toolName) == ["Bash", "Edit"])
        #expect(waiting[0].heldBy == .run && waiting[0].title == "Fix CI" && waiting[0].askedAt.timeIntervalSince1970 == 2)
        #expect(waiting[1].heldBy == .unknown("tomorrow"), "a holder of a later Mac doesn't break the list")
        #expect(waiting[0].agent == nil && waiting[1].agent == "dsh", "the first agent's decisions name none")
        #expect(waiting[0].id != waiting[1].id, "the same request id in two sessions")
        #expect(settled == [DecisionKey(sessionId: "u", requestId: "r9")])

        let ask = waiting[0].request.ask
        #expect(ask.kind == .permission && ask.allows && ask.deniesWithNote && ask.allowsAlways("edits"))
        #expect(ask.offers.last == .unknown, "a reply of a later Mac doesn't break the list")
        #expect(waiting[1].request.ask == .unknown && !waiting[1].request.ask.allows,
                "a Mac from before says nothing the app could answer with")

        let answer = try JSONEncoder().encode(Request.reply(sessionId: "s", requestId: "r1", reply: .answers([
            QuestionReply(question: "Где?", picked: ["На iPhone"], text: nil),
        ])))
        let answerObject = try #require(try JSONSerialization.jsonObject(with: answer) as? [String: Any])
        #expect(answerObject["type"] as? String == "reply" && answerObject["request_id"] as? String == "r1")
        let reply = try #require(answerObject["reply"] as? [String: Any])
        #expect(reply["type"] as? String == "answers")
        let given = try #require((reply["answers"] as? [[String: Any]])?.first)
        #expect(given["question"] as? String == "Где?" && given["picked"] as? [String] == ["На iPhone"])
        #expect(given["text"] == nil, "nothing written, nothing sent")
    }

    @Test func searchesTheMac() throws {
        let request = try JSONEncoder().encode(Request.search(query: "сборка", limit: nil, beforeMs: 9, sessionId: nil))
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "search" && object["query"] as? String == "сборка")
        #expect(object["before_ms"] as? Int == 9 && object["limit"] == nil && object["session_id"] == nil)

        // The range is in UTF-16: the emoji before it counts two.
        let frame = #"{"type":"search_hits","sessions":[{"id":"a","project":"-x","cwd":null,"title":"CI","last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":1,"size_bytes":2,"running":false}],"messages":[{"session_id":"a","line":7,"role":"assistant","snippet":"😀 Сборка падает","ranges":[[3,9]]}]}"#
        guard case .searchHits(let sessions, let messages) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("search_hits"); return
        }
        #expect(sessions.map(\.id) == ["a"])
        let hit = try #require(messages.first)
        #expect(hit.line == 7 && hit.isClaude)
        #expect(hit.highlighted.map { String(hit.snippet[$0]) } == ["Сборка"])
        guard case .searchEnd(true, 42) = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"search_end","more":true,"before_ms":42}"#.utf8)) else {
            Issue.record("search_end"); return
        }
    }

    @Test func theMacAppPairsAsAMac() throws {
        let link = try #require(PairingLink("aeon://pair?id=\(String(repeating: "a", count: 64))&token=t&name=Mac&os=macos&nonce=n0nce"))
        #expect(link.nonce == "n0nce")
        #expect(PairingLink("aeon://pair?id=\(String(repeating: "a", count: 64))&token=t")?.nonce == nil)
        let pair = try JSONEncoder().encode(Request.pair(token: "t", deviceName: "MacBook Pro", kind: "mac"))
        let object = try #require(try JSONSerialization.jsonObject(with: pair) as? [String: Any])
        #expect(object["kind"] as? String == "mac")
        let phone = try JSONEncoder().encode(Request.pair(token: "t", deviceName: "iPhone"))
        #expect((try JSONSerialization.jsonObject(with: phone) as? [String: Any])?["kind"] == nil)
    }

    @Test func takesARunOver() throws {
        let request = try JSONEncoder().encode(Request.attachRun(sessionId: "s"))
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "attach_run")
        #expect(object["session_id"] as? String == "s")
        #expect(object["events"] as? Bool == true)
        let attached = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"run_attached","started_at_ms":1500,"in_turn":false}"#.utf8))
        guard case .runAttached(1500, false) = attached else { Issue.record("run_attached"); return }
        let sent = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"message_sent","id":"m2"}"#.utf8))
        guard case .messageSent("m2") = sent else { Issue.record("message_sent"); return }
    }

    @Test func decodesTheRunsEvents() throws {
        let frames = [
            #"{"type":"run_event","event":{"type":"started","session_id":"s1"}}"#,
            #"{"type":"run_event","event":{"type":"thinking","text":"Let me"}}"#,
            #"{"type":"run_event","event":{"type":"tasks","tasks":[{"id":"b1","title":"Wait"},{"id":"b2"}]}}"#,
            #"{"type":"run_event","event":{"type":"compacting","since_ms":1500}}"#,
            #"{"type":"run_event","event":{"type":"compacting"}}"#,
            #"{"type":"run_event","event":{"type":"turn_ended","outcome":"step_limit","duration_ms":1200,"steps":3,"limit_share":0.4,"next_line":40}}"#,
            #"{"type":"run_event","event":{"type":"turn_ended","outcome":"paused","session_cost_usd":0.5}}"#,
            #"{"type":"run_event","event":{"type":"window_moved","x":1}}"#,
        ]
        let events = try frames.map { frame -> RunEvent? in
            guard case .runEvent(let event) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else { return nil }
            return event
        }
        #expect(events == [
            .started(sessionId: "s1"),
            .thinking("Let me"),
            .tasks([RunTask(id: "b1", title: "Wait"), RunTask(id: "b2", title: nil)]),
            .compacting(since: Date(timeIntervalSince1970: 1.5)),
            .compacting(since: nil),
            .turnEnded(TurnReport(outcome: .stepLimit, duration: .milliseconds(1200), steps: 3, limitShare: 0.4, nextLine: 40)),
            .turnEnded(TurnReport(outcome: .unknown, sessionCostUSD: 0.5)),
            .unknown,
        ])
        let asked = try JSONDecoder().decode(Response.self, from: Data(
            #"{"type":"permission_request","request_id":"r1","tool_name":"Bash","input":{},"parent_call":"toolu_task"}"#.utf8))
        guard case .permissionRequest(let request) = asked else { Issue.record("permission_request"); return }
        #expect(request.parentCall == "toolu_task", "a subagent's request names the call that started it")
    }

    @Test func decodesResponses() throws {
        let frames = [
            #"{"type":"caught_up","next_line":12}"#,
            #"{"type":"permission_request","request_id":"r1","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":null,"description":"List"}"#,
            #"{"type":"sessions","sessions":[{"id":"a","project":"-x","cwd":"/Users/x/app","title":null,"last_prompt":"fix it","git_branch":"main","entrypoint":"cli","updated_at_ms":1,"size_bytes":2,"running":true}]}"#,
            #"{"type":"something_new"}"#,
            #"{"type":"sessions_changed","sessions":[{"id":"b","project":"-x","cwd":null,"title":"Сборка","last_prompt":null,"git_branch":null,"entrypoint":"cli","updated_at_ms":1,"size_bytes":2,"running":false,"last_error":"rate_limit","pinned":2,"pinned_under":"a"}]}"#,
            // As `request_json_shape` in proto writes it.
            #"{"type":"agent_starting","agent":"dsh"}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .caughtUp(12, nil) = decoded[0] else { Issue.record("caught_up"); return }
        guard case .permissionRequest(let request) = decoded[1] else { Issue.record("permission"); return }
        #expect(request.input["command"]?.string == "ls")
        guard case .sessions(let sessions, false) = decoded[2] else { Issue.record("sessions"); return }
        #expect(sessions[0].displayTitle == "fix it")
        #expect(sessions[0].folderName == "app")
        #expect(sessions[0].lastError == nil)
        #expect(!sessions[0].isPinned)
        guard case .unknown("something_new") = decoded[3] else { Issue.record("unknown"); return }
        guard case .sessionsChanged(let changed, _) = decoded[4] else { Issue.record("sessions_changed"); return }
        #expect(changed[0].lastError == "rate_limit")
        #expect(changed[0].isPinned && changed[0].pinned == 2 && changed[0].pinnedUnder == "a")
        #expect(sessions[0].pinnedUnder == nil)
        guard case .agentStarting("dsh") = decoded[5] else { Issue.record("agent_starting"); return }
    }

    @Test func indentsPinnedSessionsUnderThoseShownThatTheyStartedFrom() throws {
        func session(_ id: String, under parent: String?) -> String {
            let under = parent.map { #","pinned_under":"\#($0)""# } ?? ""
            return #"{"id":"\#(id)","project":"-x","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":1,"size_bytes":1,"running":false,"pinned":0\#(under)}"#
        }
        // b and d were started from a, c from b; f from e, which isn't shown.
        let list = "[" + [session("a", under: nil), session("b", under: "a"), session("c", under: "b"), session("d", under: "a"),
                          session("f", under: "e")].joined(separator: ",") + "]"
        let sessions = try JSONDecoder().decode([SessionInfo].self, from: Data(list.utf8))
        #expect(sessions.pinnedDepths() == ["a": 0, "b": 1, "c": 2, "d": 1, "f": 0])
    }

    @Test func codexPinMovesUseTheGapInTheOriginalOrder() throws {
        func pin(_ id: String, _ place: Int) throws -> SessionInfo {
            let json = #"{"id":"\#(id)","agent":"codex","project":"p","updated_at_ms":1,"size_bytes":0,"running":false,"in_sidebar":true,"pinned":\#(place)}"#
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
        let list = try [pin("a", 0), pin("b", 1), pin("c", 2)]
        #expect(list.pinPosition(from: 0, to: 2) == PinPosition(before: "c"))
        #expect(list.pinPosition(from: 2, to: 0) == PinPosition(before: "a"))
        #expect(list.pinPosition(from: 1, to: 3) == PinPosition(before: nil))
        #expect(list.pinPosition(from: 1, to: 1) == nil)
        #expect(list.pinPosition(from: 1, to: 2) == nil)
        #expect(list.pinPosition(from: 0, to: -1) == nil)
        #expect(list.pinPosition(from: 2, to: 4) == nil)
        for before in ["c", nil] {
            let request = Request.pin(sessionId: "a", pinned: true, position: PinPosition(before: before))
            let data = try JSONEncoder().encode(request)
            let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let position = try #require(fields["position"] as? [String: String])
            #expect(position["before"] == before)
        }
    }

    @Test func pinsInTheDesktopsSidebar() throws {
        let request = try JSONEncoder().encode(Request.pin(sessionId: "s", pinned: false))
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "pin")
        #expect(object["session_id"] as? String == "s")
        #expect(object["pinned"] as? Bool == false)

        func session(_ fields: String) throws -> SessionInfo {
            let json = #"{"id":"a","project":"-x","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":1,"size_bytes":1,"running":false\#(fields)}"#
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
        // An older Mac doesn't say, and offers nothing to pin.
        #expect(try !session("").canPin)
        let pinned = try session(#","pinned":0,"in_sidebar":true"#)
        #expect(pinned.canPin && pinned.isPinnedItself && !pinned.canMovePin)
        #expect(object["position"] == nil)
        // Shown under the pinned session it was started from, it isn't pinned itself: Pin, not Unpin.
        let under = try session(#","pinned":1,"pinned_under":"b","in_sidebar":true"#)
        #expect(under.isPinned && !under.isPinnedItself)
    }

    @Test func speaksTheDesktopBridge() throws {
        // Left to the person at the Mac, and a plan that goes on in the session's own mode.
        for (reply, expected) in [(Reply.pass, ["type": "pass"]), (.approve(mode: nil), ["type": "approve"]),
                                  (.revise(message: "Короче"), ["type": "revise", "message": "Короче"])] {
            let request = try JSONEncoder().encode(Request.reply(sessionId: "s", requestId: "r", reply: reply))
            let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
            #expect(object["reply"] as? [String: String] == expected)
        }

        let frames = [
            #"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop"}"#,
            #"{"type":"desktop_state","open":false,"busy":false,"surface":null}"#,
            #"{"type":"permission_resolved","request_id":"desktop-3"}"#,
            #"{"type":"done"}"#,
            #"{"type":"sessions","sessions":[{"id":"a","project":"-x","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":1,"size_bytes":2,"running":false,"desktop":{"surface":"terminal","busy":false}}]}"#,
            #"{"type":"desktop_state","open":true,"busy":false,"surface":"desktop","compacts":true}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .desktopState(let open) = decoded[0], open == DesktopPresence(surface: "desktop", busy: true) else { Issue.record("open"); return }
        guard case .desktopState(nil) = decoded[1] else { Issue.record("closed"); return }
        guard case .permissionResolved("desktop-3") = decoded[2] else { Issue.record("resolved"); return }
        guard case .done = decoded[3] else { Issue.record("done"); return }
        guard case .sessions(let sessions, _) = decoded[4] else { Issue.record("sessions"); return }
        #expect(sessions[0].desktop?.surface == "terminal")
        // A mod that compacts for a phone says so; without the field, one that doesn't.
        #expect(sessions[0].desktop?.compacts == false)
        guard case .desktopState(let compacting) = decoded[5], compacting?.compacts == true else { Issue.record("compacts"); return }
    }

    @Test func modeAndModelGoAndComeAsTheRustSideSpellsThem() throws {
        func action(_ action: DesktopAction) throws -> [String: Any] {
            let data = try JSONEncoder().encode(Request.desktop(sessionId: "s", action: action))
            return try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["action"] as? [String: Any])
        }
        let mode = try action(.setMode("plan"))
        #expect(mode["type"] as? String == "set_mode" && mode["mode"] as? String == "plan")
        let over = try action(.override(model: "sonnet", effort: "low", title: "Sonnet"))
        #expect(over["type"] as? String == "override" && over["model"] as? String == "sonnet" && over["effort"] as? String == "low")
        let off = try action(.override(model: nil, effort: nil, title: nil))
        #expect(off["model"] == nil && off["effort"] == nil)

        // What the Rust side sends, as its test has it.
        let frames = [
            #"{"type":"desktop_state","open":true,"busy":false,"surface":"desktop","compacts":true,"settings":{"mode":"auto","model":"claude-opus-5-5","effort":"xhigh","override_model":"sonnet","sets_mode":true},"compacting_since":1764700000000}"#,
            #"{"type":"desktop_refused","error":"no"}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .desktopState(let open) = decoded[0], let settings = open?.settings else { Issue.record("settings"); return }
        #expect(settings == DesktopSettings(mode: "auto", model: "claude-opus-5-5", effort: "xhigh", overrideModel: "sonnet", setsMode: true))
        #expect(settings.isOverridden)
        #expect(open?.compactingSince == Date(timeIntervalSince1970: 1_764_700_000))
        guard case .desktopRefused("no") = decoded[1] else { Issue.record("refused"); return }
    }

    @Test func aSessionCompactingOnTheMacKeepsItsStartThroughTheCache() throws {
        let listed = #"{"surface":"desktop","busy":true,"compacting_since":1764700000000}"#
        let presence = try JSONDecoder().decode(DesktopPresence.self, from: Data(listed.utf8))
        let kept = try JSONDecoder().decode(DesktopPresence.self, from: JSONEncoder().encode(presence))
        #expect(kept == presence)
        #expect(kept.compactingSince == Date(timeIntervalSince1970: 1_764_700_000))
    }

    @Test func tellsAndCompactsTheContext() throws {
        let compact = try JSONEncoder().encode(Request.desktop(sessionId: "s", action: .compact))
        let object = try #require(JSONSerialization.jsonObject(with: compact) as? [String: Any])
        #expect((object["action"] as? [String: Any])?["type"] as? String == "compact")

        let frames = [
            #"{"type":"context","tokens":124000,"window":200000,"parts":{"system":3000,"tools":15000,"messages":106000}}"#,
            #"{"type":"context","window":1000000}"#,
            #"{"type":"compacted","error":"Claude is working"}"#,
            #"{"type":"compacted"}"#,
            #"{"type":"context_base","system":12083,"tools":44562}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .context(let full) = decoded[0] else { Issue.record("full"); return }
        #expect(full == ContextUsage(tokens: 124_000, window: 200_000, parts: ContextParts(system: 3000, tools: 15_000, messages: 106_000)))
        guard case .context(let fresh) = decoded[1] else { Issue.record("fresh"); return }
        #expect(fresh.tokens == nil && fresh.parts == nil && fresh.window == 1_000_000)
        guard case .compacted(let error) = decoded[2] else { Issue.record("refused"); return }
        #expect(error == "Claude is working")
        guard case .compacted(nil) = decoded[3] else { Issue.record("compacted"); return }
        guard case .contextBase(let base) = decoded[4] else { Issue.record("base"); return }
        #expect(base == ContextBase(system: 12_083, tools: 44_562))
    }

    @Test func sendsAWaitingMessageNowAndHearsWhatTheMacWaitsOn() throws {
        let now = try JSONEncoder().encode(Request.sendMessageNow(sessionId: "s", id: "m"))
        let object = try #require(JSONSerialization.jsonObject(with: now) as? [String: String])
        #expect(object == ["type": "send_message_now", "session_id": "s", "id": "m"])

        // What the Rust side sends, as its test has it; a daemon of before says neither.
        let frames = [
            #"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop","compacts":true,"steers":true,"waiting_for":"permission prompt"}"#,
            #"{"type":"sessions","sessions":[{"id":"a","project":"-x","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":1,"size_bytes":2,"running":false,"desktop":{"surface":"desktop","busy":true,"steers":true,"waiting_for":"dialog open"}}]}"#,
            #"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop"}"#,
            #"{"type":"context","tokens":124000,"window":1000000,"compact_at":400000}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .desktopState(let waiting?) = decoded[0] else { Issue.record("waiting"); return }
        #expect(waiting.steers && waiting.waitingFor == "permission prompt")
        guard case .sessions(let sessions, _) = decoded[1] else { Issue.record("sessions"); return }
        #expect(sessions[0].desktop?.steers == true && sessions[0].desktop?.waitingFor == "dialog open")
        guard case .desktopState(let old?) = decoded[2] else { Issue.record("old"); return }
        #expect(!old.steers && old.waitingFor == nil)
        guard case .context(let context) = decoded[3] else { Issue.record("context"); return }
        #expect(context.compactAt == 400_000)
    }

    @Test func hearsCodexHookControlsWithoutEnablingNativeSteering() throws {
        for status in ["ready", "stopping"] {
            let frame = #"{"type":"desktop_state","open":true,"busy":true,"hook_control":"\#(status)"}"#
            guard case .desktopState(let state?) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
                Issue.record("missing desktop state")
                return
            }
            #expect(state.hookControl == status && !state.steers && !state.compacts)
        }
    }

    @Test func hearsTheMessagesTheMacHolds() throws {
        // As `desktop_state` in proto's test writes them; a daemon of before says nothing of them,
        // which is not the same as holding none.
        let frames = [
            #"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop","steers":true,"messages":[{"id":"m1","text":"and the tests","at":1764700001000},{"id":"m2","text":"stop","now":true,"at":1764700002000}]}"#,
            #"{"type":"desktop_state","open":true,"busy":false,"surface":"desktop","messages":[]}"#,
            #"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop"}"#,
        ]
        let decoded = try frames.map { try JSONDecoder().decode(Response.self, from: Data($0.utf8)) }
        guard case .desktopState(let held?) = decoded[0] else { Issue.record("held"); return }
        #expect(held.messages == [
            HeldMessage(id: "m1", text: "and the tests", atMs: 1_764_700_001_000),
            HeldMessage(id: "m2", text: "stop", now: true, atMs: 1_764_700_002_000),
        ])
        #expect(held.messages?.first?.at == Date(timeIntervalSince1970: 1_764_700_001))
        guard case .desktopState(let none?) = decoded[1] else { Issue.record("none"); return }
        #expect(none.messages == [])
        guard case .desktopState(let old?) = decoded[2] else { Issue.record("old"); return }
        #expect(old.messages == nil && old.hookControl == nil)
    }

    @Test func uploadsFiles() throws {
        let request = try JSONEncoder().encode(Request.upload(name: "a.png", data: Data([0, 1, 2])))
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "upload")
        #expect(object["name"] as? String == "a.png")
        #expect(object["data"] as? String == "AAEC")
        let reply = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"uploaded","path":"/u/a.png"}"#.utf8))
        guard case .uploaded("/u/a.png") = reply else { Issue.record("uploaded"); return }
    }

    @Test func browsesFoldersOnTheHost() throws {
        let home = try JSONEncoder().encode(Request.listFolders(path: nil))
        #expect(try JSONSerialization.jsonObject(with: home) as? [String: String] == ["type": "list_folders"])
        let folder = try JSONEncoder().encode(Request.listFolders(path: "/home/me"))
        #expect(try JSONSerialization.jsonObject(with: folder) as? [String: String] == ["type": "list_folders", "path": "/home/me"])
        let frame = #"{"type":"folders","path":"/home/me","folders":["My project","Код"]}"#
        guard case .folders(let path, let names) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("folders"); return
        }
        #expect(path == "/home/me")
        #expect(names == ["My project", "Код"])
    }

    @Test func listsSlashCommands() throws {
        let request = try JSONEncoder().encode(Request.listCommands(cwd: "/Users/me/app", agent: nil))
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "list_commands")
        #expect(object["cwd"] as? String == "/Users/me/app")
        #expect(object["agent"] == nil, "a Mac from before agents takes the request as it was")
        let ofAgent = try JSONEncoder().encode(Request.listCommands(cwd: "/a", agent: "dsh"))
        #expect(try JSONSerialization.jsonObject(with: ofAgent) as? [String: String] == ["type": "list_commands", "cwd": "/a", "agent": "dsh"])
        let frame = #"{"type":"commands","commands":[{"name":"compact","description":"Clear history"},{"name":"review","description":"Review a PR","argument_hint":"<pr>"}]}"#
        guard case .commands(let commands) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("commands"); return
        }
        #expect(commands == [
            SlashCommand(name: "compact", description: "Clear history"),
            SlashCommand(name: "review", description: "Review a PR", argumentHint: "<pr>"),
        ])
    }

    @Test func listsAgentsWithTheirModes() throws {
        let request = try JSONEncoder().encode(Request.listAgents)
        #expect(try JSONSerialization.jsonObject(with: request) as? [String: String] == ["type": "list_agents"])
        // As `an_agent_leaves_out_what_it_doesnt_say` in proto writes it, and a mode of a kind this
        // app doesn't know.
        let frame = #"{"type":"agents","agents":[{"id":"claude","name":"Claude","product":"Claude Code","short":"CC","modes":[{"id":"default","kind":"ask","title":"Ask","rank":1,"offered":true},{"id":"plan","kind":"plan","title":"Plan","rank":0,"offered":true},{"id":"dontAsk","kind":"dont_ask","title":"Don't Ask"},{"id":"yolo","kind":"full_trust","title":"YOLO","rank":9}]},{"id":"dsh","name":"DeepSeek Harness","modes":[{"id":"read-only","kind":"other","title":"Read Only","rank":0,"offered":true},{"id":"workspace-write","kind":"other","title":"Workspace Write","rank":1,"offered":true}],"raises_open":true,"workspaces":true,"default_mode":"workspace-write"}]}"#
        guard case .agents(let agents) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("agents"); return
        }
        let claude = try #require(agents.first)
        #expect(claude.id == "claude" && claude.name == "Claude" && !claude.raisesOpen && !claude.workspaces && claude.defaultMode == nil)
        // Tags name the product, and the drawer's chip its letters; an agent that names neither
        // goes by its own name and its initials.
        #expect(claude.productName == "Claude Code" && claude.shortName == "CC")
        #expect(agents.last?.productName == "DeepSeek Harness" && agents.last?.shortName == "DH")
        // The mode an agent's settings start sessions in, as the plugin for DSH says it.
        #expect(agents.last?.defaultMode == "workspace-write" && agents.last?.raisesOpen == true && agents.last?.workspaces == true)
        #expect(claude.offeredModes.map(\.id) == ["default", "plan"])
        #expect(claude.mode("yolo")?.kind == .other && claude.mode("yolo")?.title == "YOLO")
        #expect(claude.mode(of: .ask)?.id == "default")
        // An open session goes only lower from here, and not to or from a mode outside the order.
        #expect(claude.canMoveOpen(from: "default", to: "plan"))
        #expect(!claude.canMoveOpen(from: "plan", to: "default"))
        #expect(!claude.canMoveOpen(from: "dontAsk", to: "plan"))
        let raising = AgentInfo(id: "dsh", name: "DeepSeek", modes: claude.modes, raisesOpen: true)
        #expect(raising.canMoveOpen(from: "plan", to: "default"))
        // Kept by the app as the Mac sent it.
        #expect(try JSONDecoder().decode([AgentInfo].self, from: JSONEncoder().encode(agents)) == agents)
    }

    @Test func readsAndSetsTheDecisionRoute() throws {
        // The Mac's names for the routes: `decision_route_json_shape` in proto checks the same.
        let read = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.decisionRoute(set: nil))) as? [String: Any])
        #expect(read["type"] as? String == "decision_route" && read["set"] == nil)
        let set = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.decisionRoute(set: .whileOpen))) as? [String: Any])
        #expect(set["set"] as? String == "while_open")
        for (name, route) in [("while_open", DecisionRoute.whileOpen), ("phone", .phone), ("mac", .mac)] {
            let frame = #"{"type":"decision_route","route":"\#(name)"}"#
            guard case .decisionRoute(let decoded) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
                Issue.record("decision_route"); return
            }
            #expect(decoded == route)
        }
    }

    @Test func readsAndSetsUpdates() throws {
        // The daemon's names: `update_json_shape` in proto checks the same.
        let read = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.update(mode: nil, check: false, install: false))) as? [String: Any])
        #expect(read as? [String: String] == ["type": "update"])
        let asked = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.update(mode: .off, check: false, install: true))) as? [String: Any])
        #expect(asked["mode"] as? String == "off" && asked["install"] as? Bool == true && asked["check"] == nil)

        let frame = #"{"type":"update","update":{"current":"0.8.0","mode":"check","latest":"0.9.0","checked_at_ms":1700000000000,"queued":true,"failed":"0.9.0"}}"#
        guard case .update(let state) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("update"); return
        }
        #expect(state == UpdateState(current: "0.8.0", mode: .check, latest: "0.9.0",
                                     checkedAt: Date(timeIntervalSince1970: 1_700_000_000), queued: true, failed: "0.9.0"))
        #expect(state.isUnderWay)
        let upToDate = #"{"type":"update","update":{"current":"0.8.0","mode":"auto"}}"#
        guard case .update(let plain) = try JSONDecoder().decode(Response.self, from: Data(upToDate.utf8)) else {
            Issue.record("update"); return
        }
        #expect(plain == UpdateState(current: "0.8.0") && !plain.isUnderWay)
    }

    @Test func listsModels() throws {
        let request = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.listModels(agent: nil))) as? [String: Any])
        #expect(request as? [String: String] == ["type": "list_models"])
        let frame = #"{"type":"models","models":[{"value":"default","is_default":true,"display_name":"Default (recommended)","description":"Opus 5.5","resolved_model":"claude-opus-5-5","effort_levels":["low","medium","high","xhigh","max"],"default_effort":"medium","fast_mode":true},{"value":"claude-opus-4-6","more":true,"display_name":"Opus 4.6"},{"value":"deepseek-official/deepseek-v4-pro","display_name":"DeepSeek-V4-Pro","short_name":"V4-Pro","description":"DeepSeek"}]}"#
        guard case .models(let models) = try JSONDecoder().decode(Response.self, from: Data(frame.utf8)) else {
            Issue.record("models"); return
        }
        #expect(models == [
            ModelOption(value: "default", displayName: "Default (recommended)", isDefault: true, description: "Opus 5.5",
                        resolvedModel: "claude-opus-5-5", effortLevels: ["low", "medium", "high", "xhigh", "max"],
                        defaultEffort: "medium", fastMode: true),
            ModelOption(value: "claude-opus-4-6", displayName: "Opus 4.6", more: true),
            // As the plugin for DSH lists it: a chip has room for the short name alone.
            ModelOption(value: "deepseek-official/deepseek-v4-pro", displayName: "DeepSeek-V4-Pro", shortName: "V4-Pro",
                        description: "DeepSeek"),
        ])
        let run = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Request.run(RunRequest(sessionId: "s", prompt: "p", model: "opus", effort: "xhigh", fast: true)))) as? [String: Any])
        #expect(run["effort"] as? String == "xhigh")
        #expect(run["fast"] as? Bool == true)
        let plain = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Request.run(RunRequest(sessionId: "s", prompt: "p")))) as? [String: Any])
        #expect(plain["effort"] == nil && plain["fast"] == nil)
        #expect(models[0].isDefault && !models[1].isDefault)
        // Kept by the app as the Mac sent it.
        let kept = try JSONDecoder().decode([ModelOption].self, from: JSONEncoder().encode(models))
        #expect(kept == models)
    }

    @Test func setsPush() throws {
        let target = PushTarget(token: "ab12", topic: "tech.app", team: "TEAM", sandbox: true, finished: true)
        let on = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.setPush(target))) as? [String: Any])
        #expect(on["type"] as? String == "set_push")
        let sent = try #require(on["target"] as? [String: Any])
        #expect(sent["token"] as? String == "ab12")
        #expect(sent["team"] as? String == "TEAM")
        #expect(sent["sandbox"] as? Bool == true)
        #expect(sent["finished"] as? Bool == true)
        let off = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.setPush(nil))) as? [String: Any])
        #expect(off["type"] as? String == "set_push")
        #expect(off["target"] == nil)
        let test = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.testPush)) as? [String: Any])
        #expect(test["type"] as? String == "test_push")
        #expect(sent["relay"] == nil)
    }

    @Test func setsPushThroughARelay() throws {
        let target = PushTarget(relay: PushRelay(url: "https://push.example", handle: "hd", key: "k"), finished: true)
        let on = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.setPush(target))) as? [String: Any])
        let sent = try #require(on["target"] as? [String: Any])
        // The Mac learns no token, app or team.
        #expect(sent["token"] == nil && sent["topic"] == nil && sent["team"] == nil)
        #expect(sent["finished"] as? Bool == true)
        let relay = try #require(sent["relay"] as? [String: Any])
        #expect(relay["url"] as? String == "https://push.example")
        #expect(relay["handle"] as? String == "hd")
        #expect(relay["key"] as? String == "k")
    }

    @Test func asksForPictures() throws {
        let line = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Request.image(.line(sessionId: "s", line: 42, index: 1)))) as? [String: Any])
        #expect(line["type"] as? String == "image")
        let source = try #require(line["source"] as? [String: Any])
        #expect(source["kind"] as? String == "line")
        #expect(source["session_id"] as? String == "s")
        #expect(source["line"] as? Int == 42)
        #expect(source["index"] as? Int == 1)
        let upload = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Request.image(.upload(path: "/u/a.jpg")))) as? [String: Any])
        #expect((upload["source"] as? [String: Any])?["path"] as? String == "/u/a.jpg")

        let reply = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"image","media_type":"image/png","data":"AAEC"}"#.utf8))
        guard case .image(let mediaType, let data) = reply else { Issue.record("image"); return }
        #expect(mediaType == "image/png")
        #expect(data == Data([0, 1, 2]))
    }

    @Test func readsRecordsStraightFromTheFrame() throws {
        let frame = Data(#"{"type":"record","line":4021,"time":"2026-11-20T10:00:01.5Z","items":[{"type":"user","text":"a/b \"q\""},{"type":"hologram"},{"type":"turn_ended","duration_ms":372000}],"meta":{"cwd":"/a","compacted":{}}}"#.utf8)
        guard case .record(let line) = try #require(Response.record(fromFrame: frame)) else { Issue.record("record"); return }
        #expect(line.line == 4021)
        #expect(line.raw == frame)
        #expect(line.record.time == Date(timeIntervalSince1970: 1795168801.5))
        // What a newer Mac adds reads as unknown, and the rest as it is: a turn's end as the plugin
        // for DSH writes it in its golden records.
        #expect(line.record.items == [.user("a/b \"q\"", pictures: []), .unknown, .turnEnded(durationMs: 372_000)])
        #expect(line.record.meta == RecordMeta(cwd: "/a", compacted: RecordMeta.Compaction(preTokens: nil)))
        // Anything else goes to the decoder; an older Mac's lines say it is older.
        #expect(Response.record(fromFrame: Data(#"{"type":"caught_up","next_line":1}"#.utf8)) == nil)
        guard case .entry = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"entry","line":1,"entry":{}}"#.utf8)) else {
            Issue.record("entry"); return
        }

        let page = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"sessions_changed","sessions":[],"removed":["x"]}"#.utf8))
        guard case .sessionsChanged([], let removed) = page, removed == ["x"] else { Issue.record("changed"); return }
        let limits = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"limits","windows":[{"kind":"five_hour","used_percent":14.0,"resets_at_ms":1795619400000},{"kind":"seven_day","used_percent":27.5}],"observed_at_ms":1}"#.utf8))
        guard case .limits(let reading) = limits else { Issue.record("limits"); return }
        #expect(reading.session?.usedPercent == 14)
        #expect(reading.week?.resetsAt == nil)
        let end = try JSONDecoder().decode(Response.self, from: Data(#"{"type":"history_end","from_line":0}"#.utf8))
        guard case .historyEnd(0) = end else { Issue.record("history_end"); return }
        let history = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Request.history(sessionId: "s", beforeLine: 9, limit: 5))) as? [String: Any]
        #expect(history?["type"] as? String == "history")
        #expect(history?["before_line"] as? Int == 9)
    }

    @Test func readsTheFilesACallGaveThePerson() throws {
        // As `files_given_read_by_the_names_the_apps_decode` in `proto/src/timeline.rs` writes them.
        let frame = Data(#"{"type":"record","line":7,"items":[{"type":"call","id":"c","tool":{"name":"SendUserFile","subject":{"text":"Two screens"},"kind":"files","caption":"Two screens","paths":["/a/1.png","/a/notes.md"],"args":{"status":"normal"}}},{"type":"result","call":"c","output":"2 files delivered to user.","pictures":[{"index":0,"width":780,"height":1688,"path":"/a/1.png"}],"files":["/a/notes.md"]}]}"#.utf8)
        guard case .record(let line) = try #require(Response.record(fromFrame: frame)) else { Issue.record("record"); return }
        guard case .call(_, let tool) = line.record.items[0], case .result(let result) = line.record.items[1] else {
            Issue.record("items"); return
        }
        #expect(tool.kind == .files(caption: "Two screens", paths: ["/a/1.png", "/a/notes.md"]))
        // A message of its own in the chat, not a step among the others.
        #expect(ToolTraits(tool).lone == .files)
        #expect(result.pictures == [PicturePlace(index: 0, width: 780, height: 1688, path: "/a/1.png")])
        #expect(result.files == ["/a/notes.md"])
        // A call that names nothing, and a result from a Mac that tells of no files.
        let bare = try JSONDecoder().decode(Tool.self, from: Data(#"{"name":"SendUserFile","kind":"files"}"#.utf8))
        #expect(bare.kind == .files(caption: nil, paths: []))
        let plain = try JSONDecoder().decode(CallResult.self, from: Data(#"{"call":"c","output":"ok","pictures":[{"index":2}]}"#.utf8))
        #expect(plain.files.isEmpty)
        #expect(plain.pictures == [PicturePlace(index: 2)])
    }

    @Test func parsesPairingLinks() {
        let id = String(repeating: "ab", count: 32)
        let link = PairingLink("aeon://pair?id=\(id)&token=tok&name=Sam%27s%20Mac")
        #expect(link?.hostId == id)
        #expect(link?.token == "tok")
        #expect(link?.hostName == "Sam's Mac")
        // From a daemon older than the field: it ran on a Mac.
        #expect(link?.os == nil && link?.isMac == true)
        let server = PairingLink("aeon://pair?id=\(id)&token=tok&name=Annex&os=linux")
        #expect(server?.os == "linux" && server?.isMac == false)
        #expect(PairingLink("https://example.com") == nil)
        #expect(PairingLink("aeon://pair?id=short&token=t") == nil)
    }
}
