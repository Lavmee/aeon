//! The models a phone can start a run with: the list Claude Code's own model picker shows, the
//! desktop app's as well, with each model's effort levels, the level it runs at by default and
//! whether it has fast mode. Claude Code gives the list in its answer to `initialize`, but not the
//! defaults: those are what `get_settings` says it applies (`applied.effort`) once `set_model`
//! has picked the model, the person's own `/effort` for it included. So while no list is kept, or
//! it is hours old, the daemon starts a Claude that only answers these and goes: it is sent no
//! message, keeps no session (`--no-session-persistence`) and runs no hooks, so no model is called
//! and nothing is written. A run of the daemon's that lists other models makes the kept list old.
//! The latest list is kept in the daemon's home for the next start. Until Claude has answered once,
//! a phone gets the aliases Claude Code has always taken.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use aeon_proto::{FrameReader, ModelOption};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

use crate::run::EFFORT_LEVELS;
use crate::store::now_ms;

/// A list this old is asked for again: Claude Code updates itself, and new models come with it.
const FRESH_FOR: Duration = Duration::from_secs(6 * 60 * 60);
/// How long Claude has for all of it: `initialize` takes a second or two, and switching to each
/// model and reading its settings most of ten more for fourteen models.
const ASK_TIMEOUT: Duration = Duration::from_secs(60);
/// After Claude couldn't answer (signed out, offline), phones get what is kept for this long.
const RETRY_AFTER: Duration = Duration::from_secs(5 * 60);

/// The kept list's format: a list kept before the defaults were read, or before it said which
/// model is the default and which the picker keeps under "More models", is asked for again.
const FORMAT: u32 = 3;

#[derive(Serialize, Deserialize, Clone)]
struct Kept {
    #[serde(default)]
    format: u32,
    seen_ms: u64,
    models: Vec<ModelOption>,
}

pub struct Models {
    /// Where the list is kept between runs of the daemon; `None` keeps it in memory only.
    path: Option<PathBuf>,
    kept: Mutex<Option<Kept>>,
    /// One Claude asked at a time, however many phones ask.
    asking: tokio::sync::Mutex<()>,
    failed_at: Mutex<Option<Instant>>,
}

impl Models {
    /// The list kept at `path`, if any.
    pub fn load(path: Option<PathBuf>) -> Self {
        let kept = path
            .as_ref()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|bytes| serde_json::from_slice::<Kept>(&bytes).ok())
            .filter(|kept| kept.format == FORMAT);
        Self { path, kept: Mutex::new(kept), asking: Default::default(), failed_at: Default::default() }
    }

    /// A message of a run this daemon started: the answer to its `initialize` lists the models,
    /// without their defaults. Other models than those kept make the list old, for the next phone
    /// that asks to have Claude asked again.
    /// `{"type":"control_response","response":{"response":{"models":[{"value":…,"displayName":…}]}}}`
    pub fn observe_run(&self, msg: &Value) {
        if msg.get("type").and_then(Value::as_str) != Some("control_response") {
            return;
        }
        let Some(listed) = msg.pointer("/response/response/models").map(parse).filter(|l| !l.is_empty()) else {
            return;
        };
        let mut kept = self.kept.lock().unwrap();
        if let Some(kept) = kept.as_mut()
            && !same_models(&kept.models, &listed)
        {
            kept.seen_ms = 0;
        }
    }

    /// The list for a phone: the one kept while it is fresh, else Claude's answer now, else the
    /// one kept however old, else the aliases.
    pub async fn for_phone(&self, claude_bin: &Path, cwd: &Path) -> Vec<ModelOption> {
        if let Some(models) = self.fresh() {
            return models;
        }
        let _asking = self.asking.lock().await;
        // Another phone's ask may have brought it meanwhile, or found Claude can't answer.
        if let Some(models) = self.fresh() {
            return models;
        }
        if self.failed_at.lock().unwrap().is_some_and(|at| at.elapsed() < RETRY_AFTER) {
            return self.kept();
        }
        match ask(claude_bin, cwd).await {
            Ok(models) if !models.is_empty() => {
                self.observe(models.clone());
                models
            }
            outcome => {
                let why = outcome.err().map_or("no models in the answer".to_string(), |e| format!("{e:#}"));
                tracing::warn!("asking Claude for its models: {why}");
                *self.failed_at.lock().unwrap() = Some(Instant::now());
                self.kept()
            }
        }
    }

    /// What Claude lists now. An empty list is an answer that failed: Claude always has a model.
    fn observe(&self, models: Vec<ModelOption>) {
        if models.is_empty() {
            return;
        }
        *self.failed_at.lock().unwrap() = None;
        let mut kept = self.kept.lock().unwrap();
        let changed = kept.as_ref().is_none_or(|k| k.models != models);
        *kept = Some(Kept { format: FORMAT, seen_ms: now_ms(), models });
        if let Some(path) = &self.path {
            // Saved with its time even when the same, so that a restart doesn't ask again.
            let saved = serde_json::to_vec(&*kept).map_err(anyhow::Error::from).and_then(|bytes| {
                let tmp = path.with_extension("json.tmp");
                std::fs::write(&tmp, bytes)?;
                std::fs::rename(&tmp, path)?;
                Ok(())
            });
            if let Err(e) = saved {
                tracing::warn!("keeping the models: {e:#}");
            }
        }
        if changed {
            tracing::info!(count = kept.as_ref().map_or(0, |k| k.models.len()), "models listed");
        }
    }

    fn fresh(&self) -> Option<Vec<ModelOption>> {
        let kept = self.kept.lock().unwrap();
        let kept = kept.as_ref()?;
        (now_ms().saturating_sub(kept.seen_ms) < FRESH_FOR.as_millis() as u64).then(|| kept.models.clone())
    }

    fn kept(&self) -> Vec<ModelOption> {
        self.kept.lock().unwrap().as_ref().map_or_else(aliases, |k| k.models.clone())
    }
}

/// The models Claude Code has always taken by alias, for a phone while Claude hasn't said which it
/// has: signed out, offline.
fn aliases() -> Vec<ModelOption> {
    [("default", "Default"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku")]
        .into_iter()
        .map(|(value, name)| ModelOption {
            value: value.into(),
            is_default: value == "default",
            more: false,
            display_name: name.into(),
            description: String::new(),
            resolved_model: None,
            effort_levels: Vec::new(),
            default_effort: None,
            fast_mode: false,
            short_name: None,
        })
        .collect()
}

/// `initialize`'s `models`, as a phone takes them; their default efforts aren't there. Claude Code's
/// picker shows the aliases first (`opus`) and keeps the full ids (`claude-opus-4-6`) under "More
/// models"; `default` is the account's default.
fn parse(list: &Value) -> Vec<ModelOption> {
    let Some(list) = list.as_array() else { return Vec::new() };
    list.iter()
        .filter_map(|m| {
            let text = |key: &str| {
                m.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string)
            };
            let value = text("value")?;
            let effort_levels = m
                .get("supportedEffortLevels")
                .and_then(Value::as_array)
                .map(|levels| {
                    levels
                        .iter()
                        .filter_map(Value::as_str)
                        .filter(|l| EFFORT_LEVELS.contains(l))
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            Some(ModelOption {
                is_default: value == "default",
                more: value.starts_with("claude-"),
                display_name: text("displayName").unwrap_or_else(|| value.clone()),
                description: text("description").unwrap_or_default(),
                resolved_model: text("resolvedModel"),
                effort_levels,
                default_effort: None,
                fast_mode: m.get("supportsFastMode").and_then(Value::as_bool).unwrap_or(false),
                short_name: None,
                value,
            })
        })
        .collect()
}

/// The same models with the same levels and fast mode, whatever their defaults.
fn same_models(kept: &[ModelOption], listed: &[ModelOption]) -> bool {
    let shape = |m: &ModelOption| (m.value.clone(), m.resolved_model.clone(), m.effort_levels.clone(), m.fast_mode);
    kept.iter().map(shape).eq(listed.iter().map(shape))
}

/// Starts Claude in `cwd` to answer `initialize`, then `set_model` and `get_settings` for each
/// model with effort, and returns the models with their defaults.
async fn ask(claude_bin: &Path, cwd: &Path) -> Result<Vec<ModelOption>> {
    let mut cmd = Command::new(claude_bin);
    cmd.args([
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--permission-prompt-tool",
        "stdio",
        "--no-session-persistence",
        "--settings",
        &json!({ "disableAllHooks": true }).to_string(),
    ])
    .current_dir(cwd)
    // The aeon mod stays out, as in the daemon's runs.
    .env("AEON_DAEMON_RUN", "1")
    .stdin(Stdio::piped())
    .stdout(Stdio::piped())
    .stderr(Stdio::null())
    .kill_on_drop(true);
    let mut child = cmd.spawn().with_context(|| format!("starting {}", claude_bin.display()))?;
    let mut claude = Asked {
        stdin: child.stdin.take().context("no stdin")?,
        stdout: FrameReader::new(child.stdout.take().context("no stdout")?),
        next: 0,
    };
    let models = tokio::time::timeout(ASK_TIMEOUT, async {
        let init = claude.ask(json!({"subtype": "initialize", "hooks": null})).await?;
        let mut models = parse(init.get("models").unwrap_or(&Value::Null));
        for model in models.iter_mut().filter(|m| !m.effort_levels.is_empty()) {
            // One model failing to switch leaves only its default unknown.
            if claude.ask(json!({"subtype": "set_model", "model": model.value})).await.is_err() {
                continue;
            }
            let settings = claude.ask(json!({"subtype": "get_settings"})).await?;
            model.default_effort = settings
                .pointer("/applied/effort")
                .and_then(Value::as_str)
                .filter(|e| model.effort_levels.iter().any(|l| l == e))
                .map(str::to_string);
        }
        anyhow::Ok(models)
    })
    .await
    .context("Claude didn't answer in time")??;
    // Closing its input ends it; dropping it ends it if it doesn't.
    drop(claude);
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    Ok(models)
}

/// A Claude asked one control request at a time, each answered before the next: the answers
/// don't keep the order of the asks, and a model switched must be switched before it is read.
struct Asked {
    stdin: tokio::process::ChildStdin,
    stdout: FrameReader<tokio::process::ChildStdout>,
    next: u32,
}

impl Asked {
    /// The answer's `response`, or the error Claude answered.
    async fn ask(&mut self, request: Value) -> Result<Value> {
        self.next += 1;
        let id = format!("ccr_models_{}", self.next);
        let line = json!({"type": "control_request", "request_id": id, "request": request});
        self.stdin.write_all(format!("{line}\n").as_bytes()).await?;
        self.stdin.flush().await?;
        while let Some(msg) = self.stdout.next::<Value>().await? {
            if msg.get("type").and_then(Value::as_str) != Some("control_response")
                || msg.pointer("/response/request_id").and_then(Value::as_str) != Some(id.as_str())
            {
                continue;
            }
            if msg.pointer("/response/subtype").and_then(Value::as_str) == Some("error") {
                let error = msg.pointer("/response/error").and_then(Value::as_str).unwrap_or("an error");
                bail!("Claude answered {error}");
            }
            return Ok(msg.pointer("/response/response").cloned().unwrap_or(Value::Null));
        }
        bail!("Claude ended without answering")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answer() -> Value {
        json!({"type": "control_response", "response": {"subtype": "success", "request_id": "ccr_1", "response": {
            "commands": [],
            "models": [
                {"value": "default", "resolvedModel": "claude-opus-5-5", "displayName": "Default (recommended)",
                 "description": "Opus 5.5 · Best for everyday, complex tasks", "supportsEffort": true,
                 "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max", "ultra"], "supportsFastMode": true},
                {"value": "haiku", "displayName": "Haiku 5.5", "description": "Fastest for quick answers"},
                {"displayName": "no value"},
            ],
        }}})
    }

    #[test]
    fn reads_the_models_claude_lists() {
        let listed = parse(answer().pointer("/response/response/models").unwrap());
        assert_eq!(
            listed[0],
            ModelOption {
                value: "default".into(),
                is_default: true,
                more: false,
                display_name: "Default (recommended)".into(),
                description: "Opus 5.5 · Best for everyday, complex tasks".into(),
                resolved_model: Some("claude-opus-5-5".into()),
                // A level the daemon can't pass on is left out.
                effort_levels: vec!["low".into(), "medium".into(), "high".into(), "xhigh".into(), "max".into()],
                default_effort: None,
                fast_mode: true,
                short_name: None,
            }
        );
        assert_eq!(listed.iter().map(|m| m.value.as_str()).collect::<Vec<_>>(), ["default", "haiku"]);
        assert!(listed[1].effort_levels.is_empty() && !listed[1].fast_mode);
        assert!(!listed[1].is_default && !listed[1].more);
        let full = parse(&json!([{"value": "claude-opus-4-6", "displayName": "Opus 4.6"}]));
        assert!(full[0].more, "the picker keeps a full id under More models");
    }

    #[test]
    fn a_phone_gets_the_aliases_until_claude_says() {
        let models = Models::load(None);
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let listed = runtime.block_on(models.for_phone(Path::new("/nonexistent/claude"), &std::env::temp_dir()));
        assert_eq!(listed.iter().map(|m| m.value.as_str()).collect::<Vec<_>>(), ["default", "opus", "sonnet", "haiku"]);
        assert!(listed[0].is_default && listed.iter().skip(1).all(|m| !m.is_default));
    }

    #[test]
    fn keeps_the_list_and_a_run_with_other_models_makes_it_old() {
        let path = std::env::temp_dir().join(format!("ccr-models-{}.json", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let models = Models::load(Some(path.clone()));
        assert!(models.fresh().is_none());
        let mut listed = parse(answer().pointer("/response/response/models").unwrap());
        listed[0].default_effort = Some("medium".into());
        models.observe(listed.clone());
        assert_eq!(models.fresh().unwrap(), listed);
        // A restart has it at once.
        assert_eq!(Models::load(Some(path.clone())).fresh().unwrap(), listed);
        // But not one kept by a daemon from before the defaults.
        let old = std::env::temp_dir().join(format!("ccr-models-old-{}.json", std::process::id()));
        std::fs::write(
            &old,
            format!(r#"{{"seen_ms":{},"models":[{{"value":"opus","display_name":"Opus"}}]}}"#, now_ms()),
        )
        .unwrap();
        assert!(Models::load(Some(old.clone())).fresh().is_none());
        let _ = std::fs::remove_file(&old);

        // A run listing the same models leaves it, defaults and all.
        models.observe_run(&json!({"type": "system", "subtype": "init"}));
        models.observe_run(&answer());
        assert_eq!(models.fresh().unwrap(), listed);
        // An answer without models says nothing.
        models.observe_run(&json!({"type": "control_response", "response": {"response": {"models": []}}}));
        assert!(models.fresh().is_some());
        // Other models: asked again next time, the old list given meanwhile.
        let mut other = answer();
        other["response"]["response"]["models"][1]["value"] = json!("sonnet");
        models.observe_run(&other);
        assert!(models.fresh().is_none());
        assert_eq!(models.kept(), listed);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn asks_a_claude_that_answers_initialize_and_goes() {
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/fake-claude.py");
        let models = Models::load(None);
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let listed = runtime.block_on(models.for_phone(&fake, &std::env::temp_dir()));
        assert_eq!(listed.iter().map(|m| m.value.as_str()).collect::<Vec<_>>(), ["default", "large", "fake-small-1"]);
        assert_eq!(listed[0].resolved_model.as_deref(), Some("fake-large"));
        // Each model's default, as Claude applies it once the model is picked.
        let defaults: Vec<_> = listed.iter().map(|m| m.default_effort.as_deref()).collect();
        assert_eq!(defaults, [Some("medium"), Some("medium"), None]);
        assert_eq!(listed[1].effort_levels.len(), 5);
        assert!(listed[0].fast_mode && !listed[2].fast_mode && listed[2].effort_levels.is_empty());
        assert_eq!(models.fresh().unwrap(), listed);
    }

    #[test]
    fn an_old_list_is_asked_for_again_but_given_if_claude_cant_answer() {
        let models = Models::load(None);
        models.observe(parse(answer().pointer("/response/response/models").unwrap()));
        models.kept.lock().unwrap().as_mut().unwrap().seen_ms -= FRESH_FOR.as_millis() as u64 + 1;
        assert!(models.fresh().is_none());
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let listed = runtime.block_on(models.for_phone(Path::new("/nonexistent/claude"), &std::env::temp_dir()));
        assert_eq!(listed.len(), 2);
        assert!(models.failed_at.lock().unwrap().is_some());
    }
}
