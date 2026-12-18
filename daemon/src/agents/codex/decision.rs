//! A Codex approval belongs to its JSON-RPC request, even when several callbacks concern
//! the same command. A phone can grant just the request it saw, never a policy amendment.

use aeon_proto::decision::{Ask, AskKind, Offer, Reply};
use aeon_proto::host::HostDecision;
use aeon_proto::timeline::{Question, QuestionOption, Subject, Tool, ToolKind};
use serde_json::{Value, json};

use super::{array, string, timeline};

pub struct Pending {
    pub id: Value,
    pub session: String,
    pub turn: String,
    method: String,
    params: Value,
    ask: Ask,
}

impl Pending {
    pub fn new(message: &Value, file: Option<&Value>) -> Option<(Self, HostDecision)> {
        let params = &message["params"];
        let session = string(&params["threadId"])?;
        let method = message["method"].as_str()?;
        let mut ask = Ask { kind: AskKind::Permission, offers: vec![Offer::Allow, Offer::Deny { note: false }] };
        let other = |name: &str, detail: String| Tool {
            name: name.into(),
            subject: Some(Subject::Text(detail)),
            kind: ToolKind::Other,
            args: Default::default(),
        };
        let tool = match method {
            "item/commandExecution/requestApproval" => {
                let mut item = params.clone();
                item["type"] = json!("commandExecution");
                let mut command = string(&params["command"]).unwrap_or_default();
                if let Some(host) = string(&params["networkApprovalContext"]["host"]) {
                    command = format!("{command}\n{host}");
                }
                if command.trim().is_empty() {
                    return None;
                }
                item["command"] = json!(command);
                if let Some(options) = params["availableDecisions"].as_array() {
                    ask.offers.retain(|o| {
                        options.iter().any(|v| match o {
                            Offer::Allow => v == "accept",
                            Offer::Deny { .. } => v == "decline" || v == "cancel",
                            _ => false,
                        })
                    });
                    if ask.offers.is_empty() {
                        return None;
                    }
                }
                let mut tool = timeline::tool(&item)?;
                if let Some(dir) = string(&params["cwd"]) {
                    tool.args.insert("cwd".into(), Value::String(dir));
                }
                tool
            }
            "item/fileChange/requestApproval" => {
                if file.is_none() && params["grantRoot"].is_null() && params["reason"].is_null() {
                    return None;
                }
                let mut tool = file
                    .and_then(timeline::tool)
                    .unwrap_or_else(|| other("fileChange", string(&params["reason"]).unwrap_or_default()));
                if let Some(item) = file
                    && array(&item["changes"]).len() > 1
                {
                    let paths = array(&item["changes"]).iter().filter_map(|c| c["path"].as_str()).collect::<Vec<_>>();
                    tool.subject = Some(Subject::Text(paths.join("\n")));
                }
                if let Some(root) = string(&params["grantRoot"]) {
                    tool.subject = Some(Subject::Path(root));
                    tool.args.insert("grantRoot".into(), params["grantRoot"].clone());
                }
                tool
            }
            "item/permissions/requestApproval" => {
                let profile = params["permissions"].as_object()?;
                other("permissions", serde_json::to_string(profile).ok()?)
            }
            "item/tool/requestUserInput" => {
                let mut questions = vec![];
                for q in array(&params["questions"]) {
                    if q["isSecret"] == true {
                        return None;
                    }
                    questions.push(Question {
                        question: string(&q["question"])?,
                        header: string(&q["header"]),
                        multi_select: false,
                        options: array(&q["options"])
                            .iter()
                            .filter_map(|o| {
                                Some(QuestionOption {
                                    label: string(&o["label"])?,
                                    description: string(&o["description"]),
                                })
                            })
                            .collect(),
                    });
                }
                if questions.is_empty() {
                    return None;
                }
                ask = Ask { kind: AskKind::Questions, offers: vec![Offer::Answers, Offer::Deny { note: false }] };
                Tool {
                    name: "request_user_input".into(),
                    subject: None,
                    kind: ToolKind::Question { questions },
                    args: Default::default(),
                }
            }
            _ => return None,
        };
        let id = message["id"].clone();
        let pending = Self {
            id: id.clone(),
            session: session.clone(),
            turn: string(&params["turnId"])?,
            method: method.into(),
            params: params.clone(),
            ask: ask.clone(),
        };
        let decision = HostDecision {
            session,
            id: id.to_string(),
            call: string(&params["itemId"]),
            parent_call: None,
            tool_name: tool.name.clone(),
            input: params.clone(),
            tool,
            ask,
            reason: string(&params["reason"]),
            // Keep the card available when the phone disconnects. A shared server can
            // also settle it from another client with serverRequest/resolved.
            beside: true,
        };
        Some((pending, decision))
    }

    pub fn answer(&self, reply: Reply) -> Value {
        let allow = self.ask.takes(&reply) && reply == Reply::Allow;
        match self.method.as_str() {
            "item/tool/requestUserInput" => {
                let mut answers = json!({});
                if let Reply::Answers { answers: mut given } = reply {
                    for q in array(&self.params["questions"]) {
                        if let Some(id) = q["id"].as_str()
                            && let Some(i) = given.iter().position(|a| q["question"] == a.question)
                        {
                            let mut a = given.remove(i);
                            a.picked.extend(a.text);
                            answers[id] = json!({"answers":a.picked});
                        }
                    }
                }
                json!({"answers":answers})
            }
            "item/permissions/requestApproval" => {
                if allow {
                    json!({"permissions":self.params["permissions"],"scope":"turn"})
                } else {
                    json!({"permissions":{}})
                }
            }
            _ => {
                let decision = if allow {
                    "accept"
                } else if self.params["availableDecisions"]
                    .as_array()
                    .is_some_and(|a| !a.iter().any(|v| v == "decline"))
                {
                    "cancel"
                } else {
                    "decline"
                };
                json!({"decision":decision})
            }
        }
    }
}

/// Unknown client tools cannot be run by Aeon. A private server still needs an answer.
pub fn unsupported(message: &Value) -> Value {
    let id = &message["id"];
    let result = match message["method"].as_str() {
        Some("item/tool/requestUserInput") => json!({"answers":{}}),
        Some("item/permissions/requestApproval") => json!({"permissions":{}}),
        Some("item/commandExecution/requestApproval" | "item/fileChange/requestApproval") => {
            json!({"decision":"cancel"})
        }
        Some("mcpServer/elicitation/request") => json!({"action":"decline"}),
        _ => return json!({"id":id,"error":{"code":-32601,"message":"Unsupported Codex request"}}),
    };
    json!({"id":id,"result":result})
}
