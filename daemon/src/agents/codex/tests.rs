use super::*;
use crate::agents::hosted::{Follow, FollowEvent};
use crate::desktop::{Desktop, DesktopEvent};
use aeon_proto::decision::{QuestionReply, Reply};
use aeon_proto::timeline::{Item, Notice};
use aeon_proto::{DecisionRoute, DesktopAction};
use tokio::process::Command;

#[test]
fn an_item_replayed_on_resume_and_in_a_summary_keeps_its_lines() {
    let mut timeline = Timeline::default();
    let item =
        json!({"id":"c","type":"commandExecution","command":"pwd","status":"completed","aggregatedOutput":"/work"});
    timeline.item("t", &item, false, None);
    timeline.item("t", &item, true, None);
    let turn = json!({"id":"t","items":[item],"status":"completed","durationMs":27});
    timeline.turn(&turn);
    timeline.turn(&turn);
    let mut saved = Timeline::default();
    saved.turn(&turn);
    assert_eq!(timeline.records, saved.records);
    assert_eq!(timeline.records.len(), 3);
    assert!(matches!(&timeline.records[1].items[0],Item::Result(r) if r.output=="/work" && !r.error));
    assert_eq!(timeline.records[2].items, [Item::TurnEnded { duration_ms: 27 }]);
}

#[test]
fn pictures_stay_out_of_the_timeline_and_search_counts_utf16() {
    let mut log = Timeline::default();
    let item = json!({"type":"userMessage","id":"m","content":[
        {"type":"text","text":"📎 Hello"},{"type":"image","url":"data:image/png;base64,AQID"},
        {"type":"image","url":"https://example.com/image"}]});
    log.item("t", &item, true, Some(1000));
    assert_eq!(log.image(0, 0).unwrap().data, "AQID");
    assert!(log.image(0, 1).is_err());
    assert!(!serde_json::to_string(&log.records).unwrap().contains("AQID"));
    let hit = log.search("s", &search::Query::new("hello").unwrap(), 1).pop().unwrap();
    assert_eq!(hit.ranges, [[3, 8]]);
    assert_eq!(hit.timestamp.as_deref(), Some("1970-01-01T00:00:01Z"));
}

#[test]
fn questions_keep_their_ids_and_secret_input_stays_local() {
    let mut message = json!({"id":"q","method":"item/tool/requestUserInput","params":{
        "threadId":"s","turnId":"t","itemId":"i","questions":[
            {"id":"target","header":"Build","question":"Which?","options":[{"label":"Mac"}]},
            {"id":"title","question":"Title?"}]}});
    let (pending, card) = Pending::new(&message, None).unwrap();
    assert_eq!(card.session, "s");
    let answers = vec![
        QuestionReply { question: "Title?".into(), picked: vec![], text: Some("Aeon".into()) },
        QuestionReply { question: "Which?".into(), picked: vec!["Mac".into()], text: None },
    ];
    assert_eq!(
        pending.answer(Reply::Answers { answers }),
        json!({"answers":{"target":{"answers":["Mac"]},"title":{"answers":["Aeon"]}}})
    );
    message["params"]["questions"][1]["isSecret"] = json!(true);
    assert!(Pending::new(&message, None).is_none());
}

#[test]
fn a_command_with_only_cancel_never_offers_to_grant_access() {
    let message = json!({"id":8,"method":"item/commandExecution/requestApproval","params":{
        "threadId":"s","turnId":"t","itemId":"i","command":"pwd","availableDecisions":["cancel"]}});
    let (pending, card) = Pending::new(&message, None).unwrap();
    assert!(!card.ask.takes(&Reply::Allow));
    assert!(card.ask.takes(&Reply::Deny { message: None }));
    assert_eq!(pending.answer(Reply::Allow), json!({"decision":"cancel"}));
}

#[test]
fn a_phone_can_only_grant_requested_permissions_for_this_turn() {
    let permissions = json!({"network":{"enabled":true}});
    let message = json!({"id":9,"method":"item/permissions/requestApproval","params":{
        "threadId":"s","turnId":"t","itemId":"i","permissions":permissions}});
    let (pending, card) = Pending::new(&message, None).unwrap();
    assert_eq!(pending.answer(Reply::Allow), json!({"scope":"turn","permissions":permissions}));
    for reply in [Reply::Pass, Reply::Deny { message: None }, Reply::AllowAlways { scope: "auto".into() }] {
        assert_eq!(pending.answer(reply), json!({"permissions":{}}));
    }
    assert!(!card.ask.takes(&Reply::AllowAlways { scope: "edits".into() }));
}

async fn next(follow: &mut Follow) -> Item {
    let Some(FollowEvent::Records(records)) = follow.events.recv().await else { panic!("Codex disconnected") };
    assert_eq!(records.len(), 1);
    records[0].items[0].clone()
}

#[tokio::test]
async fn follows_without_resuming_then_answers_steers_and_runs_the_edited_queue() {
    tokio::time::timeout(Duration::from_secs(10), async {
        let home = std::env::temp_dir().join(format!("aeon-codex-test-{}", std::process::id()));
        let desktop = Arc::new(Desktop::new(DecisionRoute::WhileOpen));
        let hosted = Arc::new(Hosted::load(&home, desktop.clone(), Arc::new(Policy::allow_all())));
        let mut command = Command::new("python3");
        command.arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/fake-codex.py"));
        let (rpc, version) = Rpc::spawn(command).await.unwrap();
        let mut changes = hosted.changes();
        let server = hosted.clone();
        let task = tokio::spawn(async move { serve(&server, home, None, rpc, version, None).await });
        while !hosted.knows("thread") {
            changes.changed().await.unwrap();
        }
        let mut follow = hosted.follow("thread", None, Some(1)).await.unwrap();
        assert_eq!((follow.followed.first_line, follow.followed.next_line), (2, 3));
        assert_eq!(next(&mut follow).await, Item::Notice { notice: Notice::Interrupted });
        assert_eq!(
            hosted.history("thread", 2, 2).await.unwrap().records[0].items,
            [Item::Text { text: "Saved answer".into() }]
        );
        let say = |id: &str| hosted.act("thread", DesktopAction::Message { text: id.into(), id: Some(id.into()) });
        say("one").await.unwrap();
        assert!(matches!(next(&mut follow).await,Item::User{text,..} if text=="one"));
        while desktop.pending("thread").is_empty() {
            sleep(Duration::from_millis(5)).await;
        }
        let prompt = desktop.pending("thread").remove(0);
        desktop.reply("thread", &prompt.request_id, Reply::Allow).unwrap();
        assert!(matches!(next(&mut follow).await,Item::Call{id,..} if id=="cmd"));
        assert!(matches!(next(&mut follow).await,Item::Result(r) if r.output=="/work"));
        say("removed").await.unwrap();
        say("now").await.unwrap();
        say("later").await.unwrap();
        hosted.queue("thread", "removed", QueueAction::Remove).await.unwrap();
        hosted.queue("thread", "later", QueueAction::Edit { text: "edited".into() }).await.unwrap();
        hosted.queue("thread", "now", QueueAction::Steer).await.unwrap();
        assert!(matches!(next(&mut follow).await,Item::User{text,..} if text=="now"));
        hosted.act("thread", DesktopAction::Interrupt).await.unwrap();
        assert_eq!(next(&mut follow).await, Item::Notice { notice: Notice::Interrupted });
        assert!(matches!(next(&mut follow).await,Item::User{text,..} if text=="edited"));
        let mut events = desktop.events();
        say("rejected").await.unwrap();
        say("dependent").await.unwrap();
        hosted.act("thread", DesktopAction::Interrupt).await.unwrap();
        assert_eq!(next(&mut follow).await, Item::Notice { notice: Notice::Interrupted });
        loop {
            if let DesktopEvent::Refused { error, .. } = &*events.recv().await.unwrap() {
                assert!(error.contains("test rejection"));
                break;
            }
        }
        assert!(hosted.queue("thread", "dependent", QueueAction::Remove).await.is_err());
        hosted.act("thread", DesktopAction::Compact).await.unwrap();
        assert_eq!(next(&mut follow).await, Item::Notice { notice: Notice::Compacted });
        assert!(matches!(next(&mut follow).await, Item::TurnEnded { .. }));
        loop {
            if let DesktopEvent::Compacted { error, .. } = &*events.recv().await.unwrap() {
                assert!(error.is_none());
                break;
            }
        }
        task.abort();
    })
    .await
    .unwrap();
}

#[test]
fn a_patch_keeps_each_files_path_and_hunk_numbers() {
    use aeon_proto::timeline::{Subject, ToolKind};
    let mut log = Timeline::default();
    log.item(
        "t",
        &json!({"type":"fileChange","id":"patch","status":"completed","changes":[
            {"path":"one","kind":{"type":"update"},"diff":"@@ -42 +42,2 @@\n-old\n+first\n+second\n"},
            {"path":"two","kind":{"type":"add"},"diff":"created\n"}
        ]}),
        true,
        None,
    );
    let Item::Call { id, tool } = &log.records[0].items[0] else { panic!() };
    assert_eq!(id, "patch");
    assert_eq!(tool.subject, Some(Subject::Path("one".into())));
    let Item::Result(result) = &log.records[1].items[0] else { panic!() };
    let h = &result.hunks.as_ref().unwrap()[0];
    assert_eq!((h.old_start, h.old_count, h.new_count), (42, 1, 2));
    assert_eq!(h.lines, ["-old", "+first", "+second"]);
    let Item::Call { id, tool } = &log.records[2].items[0] else { panic!() };
    assert_eq!(tool.subject, Some(Subject::Path("two".into())));
    assert_eq!(tool.kind, ToolKind::Write { content: "created\n".into() });
    assert!(matches!(&log.records[3].items[0], Item::Result(r) if r.call==*id && r.call!="patch"));
}

/// Desktop starts a turn between the session list and Stop. The client must discover
/// that exact turn on the shared server without issuing a new turn or taking a lock.
#[tokio::test]
async fn a_shared_server_routes_stop_even_before_the_next_poll() {
    use futures_util::{SinkExt, StreamExt};
    use tokio::net::UnixListener;
    use tokio_websockets::{Message, ServerBuilder};

    let home = std::env::temp_dir().join(format!("aeon-ws-{}", std::process::id()));
    std::fs::create_dir(&home).unwrap();
    let path = home.join("s");
    let listener = UnixListener::bind(&path).unwrap();
    let server = tokio::spawn(async move {
        let (connection, _) = listener.accept().await.unwrap();
        let (_, mut socket) = ServerBuilder::new().accept(connection).await.unwrap();
        while let Some(frame) = socket.next().await {
            let frame = frame.unwrap();
            let m: Value = serde_json::from_str(frame.as_text().unwrap()).unwrap();
            let params = &m["params"];
            let result = match m["method"].as_str().unwrap() {
                "initialize" => json!({"userAgent":"desktop"}),
                "initialized" => continue,
                "threadSection/list" => json!({"data":[]}),
                "thread/list" => json!({"data":[{"id":"chat","status":{"type":"idle"}}]}),
                "model/list" => json!({"data":[]}),
                "thread/read" => {
                    assert_eq!(params["threadId"], "chat");
                    json!({"thread":{"id":"chat","status":{"type":"active"}}})
                }
                "thread/resume" => {
                    assert_eq!(params, &json!({"threadId":"chat","excludeTurns":true}));
                    json!({"thread":{"id":"chat"}})
                }
                "thread/turns/list" => json!({"data":[{"id":"active","status":"inProgress"}]}),
                "turn/interrupt" => {
                    assert_eq!(params, &json!({"threadId":"chat","turnId":"active"}));
                    json!({})
                }
                method => panic!("unexpected request {method}"),
            };
            socket.send(Message::text(json!({"id":m["id"],"result":result}).to_string())).await.unwrap();
        }
    });
    tokio::time::timeout(Duration::from_secs(5), async {
        let hosted = Arc::new(Hosted::load(&home, Arc::new(Desktop::default()), Arc::new(Policy::allow_all())));
        let mut changes = hosted.changes();
        let (rpc, version) = Rpc::open(Some(path.clone())).await.unwrap();
        let link = hosted.clone();
        let socket = path.clone();
        let uploads = home.clone();
        let adapter = tokio::spawn(async move { serve(&link, uploads, Some(socket), rpc, version, None).await });
        while !hosted.knows("chat") {
            changes.changed().await.unwrap();
        }
        assert_eq!(hosted.codex_socket().as_ref(), Some(&path));
        hosted.act("chat", DesktopAction::Interrupt).await.unwrap();
        adapter.abort();
        server.abort();
        while hosted.codex_socket().is_some() {
            changes.changed().await.unwrap();
        }
    })
    .await
    .unwrap();
    std::fs::remove_dir_all(&home).unwrap();
}

#[tokio::test]
async fn a_private_desktop_keeps_its_turn_and_reads_the_phones_queue() {
    private_desktop(false).await;
}

#[tokio::test]
async fn a_private_desktop_accepts_controls_only_for_the_selected_turn() {
    private_desktop(true).await;
}

async fn private_desktop(hooks: bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        let id = "01911111-1111-7777-8888-111111111111";
        let home = std::env::temp_dir().join(format!("aeon-codex-owner-{hooks}-{}", std::process::id()));
        std::fs::create_dir(&home).unwrap();
        let locks = home.join("thread-writer-locks");
        std::fs::create_dir(&locks).unwrap();
        let lock = std::fs::File::create(locks.join(format!("{id}.lock"))).unwrap();
        lock.try_lock().unwrap();
        let desktop = Arc::new(Desktop::default());
        let hosted = Arc::new(Hosted::load(&home, desktop.clone(), Arc::new(Policy::allow_all())));
        let mut command = Command::new("python3");
        command.arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/fake-codex.py")).arg(id);
        if hooks {
            command.arg("--hooks");
        }
        let (rpc, version) = Rpc::spawn(command).await.unwrap();
        let mut changes = hosted.changes();
        let link = hosted.clone();
        let dir = home.clone();
        let task = tokio::spawn(async move { serve(&link, dir.clone(), None, rpc, version, Some(dir)).await });
        while desktop.presence(id).is_none() {
            changes.changed().await.unwrap();
        }
        let state = desktop.presence(id).unwrap();
        assert!(state.busy && !state.steers && !state.compacts && state.settings.is_none());
        let mut follow = hosted.follow(id, None, None).await.unwrap();
        assert_eq!(follow.followed.next_line, 1, "no false interruption");
        assert!(matches!(next(&mut follow).await, Item::User { text, .. } if text == "Started on Mac"));
        if hooks {
            check_controls(&home, &hosted, &desktop, id).await;
        } else {
            assert!(hosted.act(id, DesktopAction::Interrupt).await.is_err());
            check_permissions(&home, &desktop, id).await;
            hosted.act(id, DesktopAction::Message { id: Some("phone".into()), text: "first".into() }).await.unwrap();
            // Repeating the same pending submission does not append it a second time.
            hosted.act(id, DesktopAction::Message { id: Some("phone".into()), text: "first".into() }).await.unwrap();
            assert_eq!(desktop.messages(id).unwrap().len(), 1);
            assert_eq!(desktop.messages(id).unwrap()[0].text, "first");
            assert!(hosted.queue(id, "phone", QueueAction::Steer).await.is_err());
            assert!(hosted.queue(id, "mac", QueueAction::Remove).await.is_err());
            hosted.queue(id, "phone", QueueAction::Edit { text: "edited".into() }).await.unwrap();
            assert_eq!(desktop.messages(id).unwrap()[0].text, "edited");
            hosted.queue(id, "phone", QueueAction::Remove).await.unwrap();
            assert_eq!(desktop.messages(id), Some(vec![]));
            assert!(!desktop.presence(id).unwrap().busy);
            hosted
                .act(id, DesktopAction::Message { id: Some("next".into()), text: "while idle".into() })
                .await
                .unwrap();
            assert_eq!(desktop.messages(id).unwrap()[0].id, "next");
        }
        drop(lock);
        drop(follow);
        task.abort();
        while desktop.presence(id).is_some() {
            changes.changed().await.unwrap();
        }
        std::fs::remove_dir_all(home).unwrap();
    })
    .await
    .unwrap();
}

async fn check_controls(home: &std::path::Path, hosted: &Arc<Hosted>, desktop: &Desktop, id: &str) {
    use aeon_proto::HookControl;

    let hook = async |event: &str, turn: &str| {
        let mut stream = UnixStream::connect(home.join("codex.sock")).await.unwrap();
        let input = json!({"session_id":id,"turn_id":turn,"hook_event_name":event});
        write_frame(&mut stream, &input).await.unwrap();
        FrameReader::new(stream).next::<Value>().await.unwrap()
    };
    assert_eq!(desktop.presence(id).unwrap().hook_control, Some(HookControl::Ready));
    let send = async |text: &str| {
        hosted.act(id, DesktopAction::Message { id: Some("phone".into()), text: text.into() }).await.unwrap();
        hosted.queue(id, "phone", QueueAction::Steer).await.unwrap();
    };
    send("first").await;
    assert!(hook("PreToolUse", "old").await.is_none());
    assert!(desktop.messages(id).unwrap()[0].now);
    let output = hook("PostToolUse", "live").await.unwrap();
    assert!(output["hookSpecificOutput"]["additionalContext"].as_str().unwrap().contains("first"));
    assert!(hook("Stop", "live").await.is_none());
    assert_eq!(desktop.messages(id), Some(vec![]));
    send("edited").await;
    hosted.queue(id, "phone", QueueAction::Edit { text: "later".into() }).await.unwrap();
    assert!(hook("Stop", "live").await.is_none());
    assert!(!desktop.messages(id).unwrap()[0].now);
    hosted.queue(id, "phone", QueueAction::Steer).await.unwrap();
    assert_eq!(hook("Stop", "live").await.unwrap(), json!({"decision":"block","reason":"later"}));
    send("next turn").await;
    hosted.act(id, DesktopAction::Interrupt).await.unwrap();
    assert_eq!(desktop.presence(id).unwrap().hook_control, Some(HookControl::Stopping));
    assert!(desktop.presence(id).unwrap().busy);
    assert!(!desktop.messages(id).unwrap()[0].now);
    assert!(hook("PreToolUse", "next").await.is_none());
    for _ in 0..2 {
        let output = hook("PreToolUse", "live").await.unwrap();
        assert_eq!(output["hookSpecificOutput"]["permissionDecision"], "deny");
    }
    assert_eq!(hook("Stop", "live").await.unwrap(), json!({"continue":false}));
    assert_eq!(desktop.messages(id).unwrap()[0].text, "next turn");
}

async fn check_permissions(home: &std::path::Path, desktop: &Arc<Desktop>, id: &str) {
    use tokio::io::AsyncReadExt;

    let input = json!({"hook_event_name":"PermissionRequest","session_id":id,"turn_id":"live",
        "cwd":"/work","tool_name":"Bash","tool_input":{"command":"echo test","description":"Check output"}});
    let connect = async |value: &Value| {
        let mut stream = UnixStream::connect(home.join("codex.sock")).await.unwrap();
        write_frame(&mut stream, value).await.unwrap();
        stream
    };
    // An unwatched command and an old turn both fall through to Codex.
    assert!(connect(&input).await.read_u8().await.is_err());
    let _watch = desktop.watch(id);
    for (field, value) in [("turn_id", "old"), ("hook_event_name", "PreToolUse"), ("tool_name", "other")] {
        let mut invalid = input.clone();
        invalid[field] = json!(value);
        assert!(connect(&invalid).await.read_u8().await.is_err());
    }
    let mut events = desktop.events();
    for (reply, byte) in [(Reply::Allow, Some(b'+')), (Reply::Deny { message: None }, Some(b'-')), (Reply::Pass, None)]
    {
        let mut stream = connect(&input).await;
        let ask = loop {
            if let DesktopEvent::Permission { ask, .. } = events.recv().await.unwrap().as_ref() {
                break ask.clone();
            }
        };
        assert_eq!(ask.input["command"], "echo test");
        assert_eq!(ask.tool.args["cwd"], "/work");
        assert_eq!(ask.description.as_deref(), Some("Check output"));
        let key = &ask.request_id;
        assert!(desktop.reply("wrong", key, Reply::Allow).is_err());
        assert!(desktop.reply(id, key, Reply::AllowAlways { scope: "session".into() }).is_err());
        desktop.reply(id, key, reply).unwrap();
        assert_eq!(stream.read_u8().await.ok(), byte);
        assert!(desktop.reply(id, key, Reply::Allow).is_err());
    }
    let stream = connect(&input).await;
    while desktop.pending(id).is_empty() {
        sleep(Duration::from_millis(5)).await;
    }
    drop(stream);
    while !desktop.pending(id).is_empty() {
        sleep(Duration::from_millis(5)).await;
    }
}

#[tokio::test]
async fn the_phone_changes_pins_without_starting_or_resuming_a_turn() {
    use aeon_proto::PinPosition;

    let home = std::env::temp_dir().join(format!("aeon-codex-sidebar-{}", crate::server::new_uuid().unwrap()));
    let hosted = Arc::new(Hosted::load(&home, Arc::new(Desktop::default()), Arc::new(Policy::allow_all())));
    let mut command = Command::new("python3");
    command.arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/fake-codex.py"));
    let (rpc, version) = Rpc::spawn(command).await.unwrap();
    let mut changes = hosted.changes();
    let link = hosted.clone();
    let uploads = home.clone();
    let task = tokio::spawn(async move { serve(&link, uploads, None, rpc, version, None).await });
    tokio::time::timeout(Duration::from_secs(10), async {
        while !hosted.knows("thread") {
            changes.changed().await.unwrap();
        }
        let order = || {
            let mut rows = hosted.sessions();
            assert!(rows.iter().all(|s| s.in_sidebar));
            rows.retain(|s| s.pinned.is_some());
            rows.sort_by_key(|s| s.pinned);
            rows.into_iter().map(|s| s.id).collect::<Vec<_>>()
        };
        let pin = |pinned, position| hosted.pin("thread".into(), pinned, position);
        let before = |id: &str| Some(PinPosition { before: Some(id.into()) });
        assert_eq!(order(), ["second"]);
        assert!(pin(true, before("second")).await.is_err());
        pin(true, None).await.unwrap();
        assert_eq!(order(), ["second", "thread"]);
        pin(true, before("second")).await.unwrap();
        assert_eq!(order(), ["thread", "second"]);
        pin(true, None).await.unwrap();
        assert!(pin(false, before("second")).await.is_err());
        for id in ["thread", "other", "unknown"] {
            assert!(pin(true, before(id)).await.is_err());
        }
        assert_eq!(order(), ["thread", "second"]);
        pin(true, Some(PinPosition { before: None })).await.unwrap();
        assert_eq!(order(), ["second", "thread"]);
        pin(false, None).await.unwrap();
        pin(false, None).await.unwrap();
        assert_eq!(order(), ["second"]);
    })
    .await
    .unwrap();
    task.abort();
    while hosted.online("thread") {
        changes.changed().await.unwrap();
    }
    let _ = std::fs::remove_dir_all(home);
}
