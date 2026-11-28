//! Claude Code's own files on this machine, for a phone that keeps two machines in step
//! (`Request::ClaudeInventory`, `ClaudeRead`, `ClaudeWrite`): projects' memory, skills, mods and
//! settings. Machines don't talk to each other: the phone matches their inventories (projects
//! by their git remote, as paths differ between machines), decides what goes where, and carries
//! the files. The daemon lists, reads and writes, and only there: a project's memory, a skill,
//! keys of `settings.json`.

use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use aeon_proto::{
    ClaudeEntry, ClaudeFile, ClaudeInventory, ClaudePlugin, ClaudeProject, PluginInstall, PluginResult, PluginSource,
};
use anyhow::{Context, Result, bail};
use data_encoding::BASE64;
use serde_json::{Map, Value};

/// The mods' keys of `settings.json`: they come and go with `ClaudeWrite`'s `plugins`.
const PLUGIN_KEYS: [&str; 2] = ["enabledPlugins", "extraKnownMarketplaces"];
/// Skills the account keeps in step itself.
const SYNCED_SKILLS: &str = "synced";
/// How long installing one mod may take: its marketplace is cloned first.
const INSTALL_TIMEOUT: Duration = Duration::from_secs(300);

pub struct ClaudeFiles {
    /// Claude Code's folder, `~/.claude`.
    root: PathBuf,
    /// Each project's git remote as last read: one on a disk that isn't there now keeps it.
    remotes: PathBuf,
    /// Where clones Claude Code has no folder for yet are looked for. None on a Mac: every
    /// project there is Claude's own already, and a search of the home would ask for access to
    /// Documents and the like.
    clone_roots: Vec<PathBuf>,
}

impl ClaudeFiles {
    pub fn new(root: PathBuf, home: &Path) -> Self {
        let clone_roots = if cfg!(target_os = "macos") {
            Vec::new()
        } else {
            dirs::home_dir().into_iter().chain(["/srv", "/opt", "/home"].map(PathBuf::from)).collect()
        };
        Self { root, remotes: home.join("claude-remotes.json"), clone_roots }
    }

    /// Blocking: reads every project's folder and a transcript of each.
    pub fn inventory(&self) -> ClaudeInventory {
        let mut known: HashMap<String, String> =
            std::fs::read(&self.remotes).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        let mut projects = Vec::new();
        let mut keys = HashSet::new();
        for entry in std::fs::read_dir(self.root.join("projects")).into_iter().flatten().flatten() {
            let Ok(key) = entry.file_name().into_string() else { continue };
            let folder = entry.path();
            if !folder.is_dir() {
                continue;
            }
            let path = transcript_cwd(&folder, &key);
            let remote = path.as_deref().and_then(|p| git_remote(Path::new(p))).or_else(|| known.get(&key).cloned());
            let Some(remote) = remote else { continue };
            known.insert(key.clone(), remote.clone());
            let memory = listing(&folder.join("memory"), &format!("projects/{key}/memory"));
            keys.insert(key.clone());
            projects.push(ClaudeProject { key, path, remote, memory });
        }
        for clone in clones(&self.clone_roots) {
            let key = sanitize(&clone.to_string_lossy());
            if keys.contains(&key) {
                continue;
            }
            if let Some(remote) = git_remote(&clone) {
                projects.push(ClaudeProject {
                    key,
                    path: Some(clone.to_string_lossy().into_owned()),
                    remote,
                    memory: Vec::new(),
                });
            }
        }
        if let Ok(bytes) = serde_json::to_vec_pretty(&known) {
            let _ = std::fs::write(&self.remotes, bytes);
        }

        let mut skills = Vec::new();
        for skill in std::fs::read_dir(self.root.join("skills")).into_iter().flatten().flatten() {
            let name = skill.file_name().to_string_lossy().into_owned();
            if name == SYNCED_SKILLS || name.starts_with('.') || !skill.path().is_dir() {
                continue;
            }
            walk(&skill.path(), &format!("skills/{name}"), &mut skills);
        }

        let mut settings = self.settings();
        let enabled = settings.get("enabledPlugins").and_then(Value::as_object).cloned().unwrap_or_default();
        let declared = settings.get("extraKnownMarketplaces").and_then(Value::as_object).cloned().unwrap_or_default();
        let added: Map<String, Value> = std::fs::read(self.root.join("plugins/known_marketplaces.json"))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        let plugins = enabled
            .iter()
            .map(|(id, on)| {
                let market = id.rsplit_once('@').map_or("", |(_, m)| m);
                let source = declared
                    .get(market)
                    .or_else(|| added.get(market))
                    .and_then(|m| m.get("source"))
                    .and_then(plugin_source);
                ClaudePlugin { id: id.clone(), enabled: on.as_bool().unwrap_or(false), source }
            })
            .collect();
        for key in PLUGIN_KEYS {
            settings.remove(key);
        }
        ClaudeInventory { projects, skills, plugins, settings }
    }

    pub fn read(&self, paths: &[String]) -> Result<Vec<ClaudeFile>> {
        paths
            .iter()
            .map(|path| {
                let full = self.allowed(path)?;
                let data = std::fs::read(&full).with_context(|| format!("reading {path}"))?;
                Ok(ClaudeFile { path: path.clone(), data: BASE64.encode(&data), mtime_ms: mtime_ms(&full) })
            })
            .collect()
    }

    /// Each file whole, with its modification time, in place of what was there: written beside
    /// it and renamed, so that Claude never reads half of one.
    pub fn write(&self, files: &[ClaudeFile], settings: &Map<String, Value>) -> Result<usize> {
        for file in files {
            let full = self.allowed(&file.path)?;
            let data = BASE64.decode(file.data.as_bytes()).with_context(|| format!("decoding {}", file.path))?;
            let at = UNIX_EPOCH + Duration::from_millis(file.mtime_ms);
            write_whole(&full, &data, Some(at))?;
        }
        if !settings.is_empty() {
            if let Some(key) = settings.keys().find(|k| PLUGIN_KEYS.contains(&k.as_str())) {
                bail!("{key} changes with the mods, not as a setting");
            }
            let mut current = self.settings();
            for (key, value) in settings {
                current.insert(key.clone(), value.clone());
            }
            let text = serde_json::to_string_pretty(&Value::Object(current))? + "\n";
            write_whole(&self.root.join("settings.json"), text.as_bytes(), None)?;
        }
        Ok(files.len())
    }

    fn settings(&self) -> Map<String, Value> {
        std::fs::read(self.root.join("settings.json"))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    /// A project's memory file (`projects/<key>/memory/<name>`) or a skill's
    /// (`skills/<name>/…`, not `synced`), nothing else: no `..`, no hidden names.
    fn allowed(&self, path: &str) -> Result<PathBuf> {
        let parts: Vec<&str> = Path::new(path)
            .components()
            .map(|c| match c {
                Component::Normal(part) => part.to_str().filter(|p| !p.starts_with('.')),
                _ => None,
            })
            .collect::<Option<_>>()
            .with_context(|| format!("not a path of the inventory: {path}"))?;
        let fits = match parts.as_slice() {
            ["projects", _, "memory", _] => true,
            ["skills", name, _, ..] => *name != SYNCED_SKILLS,
            _ => false,
        };
        if !fits {
            bail!("not a project's memory or a skill: {path}");
        }
        Ok(self.root.join(path))
    }
}

/// Adds each mod's marketplace, then installs it from there, with the machine's own `claude`.
pub async fn install(claude: &Path, plugins: &[PluginInstall]) -> Vec<PluginResult> {
    let mut results = Vec::new();
    for plugin in plugins {
        // A marketplace added before says so and fails: the install goes on either way.
        let _ = claude_plugin(claude, &["marketplace", "add", &plugin.source]).await;
        let (ok, note) = match claude_plugin(claude, &["install", &plugin.id]).await {
            Ok((ok, out)) => (ok, out),
            Err(e) => (false, format!("{e:#}")),
        };
        results.push(PluginResult { id: plugin.id.clone(), ok, note: tail(&note, 300) });
    }
    results
}

async fn claude_plugin(claude: &Path, args: &[&str]) -> Result<(bool, String)> {
    let mut command = tokio::process::Command::new(claude);
    command.arg("plugin").args(args).stdin(std::process::Stdio::null()).kill_on_drop(true);
    let out = tokio::time::timeout(INSTALL_TIMEOUT, command.output()).await.context("took too long")??;
    let text =
        String::from_utf8_lossy(if out.stderr.is_empty() { &out.stdout } else { &out.stderr }).trim().to_string();
    Ok((out.status.success(), text))
}

fn tail(text: &str, max_chars: usize) -> String {
    let count = text.chars().count();
    text.chars().skip(count.saturating_sub(max_chars)).collect()
}

fn write_whole(path: &Path, data: &[u8], modified: Option<SystemTime>) -> Result<()> {
    let parent = path.parent().context("no folder")?;
    std::fs::create_dir_all(parent)?;
    let name = path.file_name().context("no name")?.to_string_lossy();
    let tmp = parent.join(format!(".{name}.sync"));
    let file = std::fs::File::create(&tmp)?;
    std::io::Write::write_all(&mut &file, data)?;
    if let Some(at) = modified {
        file.set_modified(at)?;
    }
    drop(file);
    std::fs::rename(&tmp, path)?;
    Ok(())
}

/// `{"source": "github", "repo": "owner/repo"}` and the like, as `claude plugin marketplace add`
/// takes them.
fn plugin_source(source: &Value) -> Option<PluginSource> {
    let kind = source.get("source")?.as_str()?.to_string();
    let value = ["repo", "url", "path", "package"].iter().find_map(|k| source.get(*k)?.as_str())?.to_string();
    let remote = (kind == "directory").then(|| git_remote(Path::new(&value))).flatten();
    Some(PluginSource { kind, value, remote })
}

/// The files in `folder` (not hidden ones, not folders), as `prefix/<name>`.
fn listing(folder: &Path, prefix: &str) -> Vec<ClaudeEntry> {
    let mut out: Vec<ClaudeEntry> = std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.path().is_file() && !e.file_name().to_string_lossy().starts_with('.'))
        .map(|e| ClaudeEntry {
            path: format!("{prefix}/{}", e.file_name().to_string_lossy()),
            mtime_ms: mtime_ms(&e.path()),
        })
        .collect();
    out.sort_by(|a, b| a.path.cmp(&b.path));
    out
}

fn walk(folder: &Path, prefix: &str, out: &mut Vec<ClaudeEntry>) {
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let path = entry.path();
        if path.is_dir() {
            walk(&path, &format!("{prefix}/{name}"), out);
        } else if path.is_file() {
            out.push(ClaudeEntry { path: format!("{prefix}/{name}"), mtime_ms: mtime_ms(&path) });
        }
    }
}

fn mtime_ms(path: &Path) -> u64 {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_millis() as u64)
}

/// The folder a project's sessions ran in, from its newest transcripts: the `cwd` that is the
/// project's own (its key is that path, sanitized). A session may have started elsewhere and
/// moved here, so the end of a transcript is read too; failing that, the first `cwd` seen.
fn transcript_cwd(folder: &Path, key: &str) -> Option<String> {
    let mut transcripts: Vec<(SystemTime, PathBuf)> = std::fs::read_dir(folder)
        .ok()?
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "jsonl"))
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
        .collect();
    transcripts.sort_by_key(|t| std::cmp::Reverse(t.0));
    let mut first = None;
    for (_, path) in transcripts.into_iter().take(3) {
        for cwd in cwds(&path) {
            if sanitize(&cwd) == key {
                return Some(cwd);
            }
            first.get_or_insert(cwd);
        }
    }
    first
}

/// The `cwd`s of a transcript's first 200 lines and of its last 256 KB.
fn cwds(path: &Path) -> Vec<String> {
    const TAIL: u64 = 256 * 1024;
    let Ok(mut file) = std::fs::File::open(path) else { return Vec::new() };
    let mut lines: Vec<String> = BufReader::new(&file).lines().take(200).map_while(Result::ok).collect();
    let len = file.metadata().map_or(0, |m| m.len());
    if len > TAIL && std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(len - TAIL)).is_ok() {
        // The first line there is cut: skipped.
        lines.extend(BufReader::new(&file).lines().skip(1).map_while(Result::ok));
    }
    lines
        .iter()
        .filter(|line| line.contains("\"cwd\""))
        .filter_map(|line| serde_json::from_str::<Value>(line).ok()?.get("cwd")?.as_str().map(String::from))
        .collect()
}

/// The `origin` remote of the repository at `dir` as `host/owner/repo`, from its git config:
/// a worktree's `.git` file points at the repository's own.
pub fn git_remote(dir: &Path) -> Option<String> {
    let dot = dir.join(".git");
    let config = if dot.is_dir() {
        dot.join("config")
    } else {
        let pointer = std::fs::read_to_string(&dot).ok()?;
        let gitdir = PathBuf::from(pointer.trim().strip_prefix("gitdir:")?.trim());
        let gitdir = if gitdir.is_relative() { dir.join(gitdir) } else { gitdir };
        let common =
            std::fs::read_to_string(gitdir.join("commondir")).ok().map_or(gitdir.clone(), |c| gitdir.join(c.trim()));
        common.join("config")
    };
    origin_url(&std::fs::read_to_string(config).ok()?).and_then(|url| normalize_remote(&url))
}

fn origin_url(config: &str) -> Option<String> {
    let mut in_origin = false;
    for line in config.lines().map(str::trim) {
        if line.starts_with('[') {
            in_origin = line == r#"[remote "origin"]"#;
        } else if in_origin
            && let Some((key, value)) = line.split_once('=')
            && key.trim() == "url"
        {
            return Some(value.trim().to_string());
        }
    }
    None
}

/// `git@github.com:owner/repo.git`, `https://github.com/owner/repo` → `github.com/owner/repo`.
pub fn normalize_remote(url: &str) -> Option<String> {
    let url = url.trim();
    let (host, path) = if let Some((_, rest)) = url.split_once("://") {
        let (authority, path) = rest.split_once('/')?;
        (authority.rsplit('@').next()?.split(':').next()?, path)
    } else {
        // scp-like, `[user@]host:path`; a local path has no host.
        let (user_host, path) = url.split_once(':')?;
        if user_host.is_empty() || user_host.contains('/') {
            return None;
        }
        (user_host.rsplit('@').next()?, path)
    };
    let path = path.trim_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path);
    (!host.is_empty() && !path.is_empty()).then(|| format!("{}/{path}", host.to_lowercase()))
}

/// The folder Claude Code keeps a project under: every other character than letters and digits
/// of its path as `-`.
pub fn sanitize(path: &str) -> String {
    path.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}

/// Clones under `roots` that Claude Code has no folder for yet: where a phone may bring a
/// project's memory before its first session there.
fn clones(roots: &[PathBuf]) -> Vec<PathBuf> {
    const SKIP: [&str; 14] = [
        "node_modules",
        "target",
        "dist",
        "build",
        "venv",
        "go",
        "proc",
        "sys",
        "snap",
        "tmp",
        "cache",
        "Library",
        "vendor",
        "site-packages",
    ];
    fn search(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        let entries: Vec<_> = entries.flatten().collect();
        if entries.iter().any(|e| e.file_name() == ".git" && e.path().is_dir()) {
            out.push(dir.to_path_buf());
            return;
        }
        if depth == 0 {
            return;
        }
        for entry in entries {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || SKIP.contains(&name.as_str()) {
                continue;
            }
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                search(&entry.path(), depth - 1, out);
            }
        }
    }
    let mut out = Vec::new();
    for root in roots {
        search(root, 4, &mut out);
    }
    out.sort();
    out.dedup();
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remotes_are_told_apart_by_host_and_path() {
        for url in [
            "git@github.com:Lavmee/aeon.git",
            "https://github.com/Lavmee/aeon",
            "ssh://git@GitHub.com:22/Lavmee/aeon.git/",
        ] {
            assert_eq!(normalize_remote(url).as_deref(), Some("github.com/Lavmee/aeon"), "{url}");
        }
        assert_eq!(normalize_remote("/srv/git/repo.git"), None);
        assert_eq!(normalize_remote("../other"), None);
        let config = "[core]\n\tbare = false\n[remote \"upstream\"]\n\turl = https://x.org/a/b\n[remote \"origin\"]\n\turl = git@github.com:o/r.git\n";
        assert_eq!(origin_url(config).as_deref(), Some("git@github.com:o/r.git"));
        assert_eq!(sanitize("/Users/sam/GitHub/aeon"), "-Users-sam-GitHub-aeon");
    }

    #[test]
    fn lists_reads_and_writes_only_memory_skills_and_settings() {
        let dir = std::env::temp_dir().join(format!("ccr-claude-files-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let root = dir.join("claude");
        let repo = dir.join("repo");
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        std::fs::write(repo.join(".git/config"), "[remote \"origin\"]\n\turl = https://github.com/o/r.git\n").unwrap();
        let key = sanitize(&repo.to_string_lossy());
        std::fs::create_dir_all(root.join(format!("projects/{key}/memory"))).unwrap();
        std::fs::write(
            root.join(format!("projects/{key}/s.jsonl")),
            format!("{{\"type\":\"user\",\"cwd\":{:?}}}\n", repo.to_string_lossy()),
        )
        .unwrap();
        std::fs::write(root.join(format!("projects/{key}/memory/MEMORY.md")), "- [A](a.md)\n").unwrap();
        std::fs::create_dir_all(root.join("skills/mine/refs")).unwrap();
        std::fs::write(root.join("skills/mine/SKILL.md"), "skill").unwrap();
        std::fs::write(root.join("skills/mine/refs/more.md"), "more").unwrap();
        std::fs::create_dir_all(root.join("skills/synced/x")).unwrap();
        std::fs::write(root.join("skills/synced/x/SKILL.md"), "account").unwrap();
        std::fs::write(
            root.join("settings.json"),
            r#"{"theme":"dark","enabledPlugins":{"p@m":true},"extraKnownMarketplaces":{"m":{"source":{"source":"github","repo":"o/m"}}}}"#,
        )
        .unwrap();

        let mut files = ClaudeFiles::new(root.clone(), &dir);
        files.clone_roots = vec![dir.join("clones")];
        std::fs::create_dir_all(dir.join("clones/other/.git")).unwrap();
        std::fs::write(
            dir.join("clones/other/.git/config"),
            "[remote \"origin\"]\n\turl = git@github.com:o/other.git\n",
        )
        .unwrap();
        let inventory = files.inventory();
        assert_eq!(inventory.projects.len(), 2, "{:?}", inventory.projects);
        assert_eq!(inventory.projects[0].remote, "github.com/o/r");
        // A clone with no Claude folder yet: its memory would go under its path's key.
        assert_eq!(inventory.projects[1].remote, "github.com/o/other");
        assert!(inventory.projects[1].memory.is_empty() && inventory.projects[1].key.ends_with("-clones-other"));
        assert_eq!(inventory.projects[0].memory[0].path, format!("projects/{key}/memory/MEMORY.md"));
        let skills: Vec<_> = inventory.skills.iter().map(|e| e.path.as_str()).collect();
        assert!(
            skills.contains(&"skills/mine/SKILL.md")
                && skills.contains(&"skills/mine/refs/more.md")
                && skills.len() == 2,
            "{skills:?}"
        );
        assert_eq!(inventory.plugins[0].source.as_ref().map(|s| s.value.as_str()), Some("o/m"));
        assert!(inventory.settings.contains_key("theme") && !inventory.settings.contains_key("enabledPlugins"));

        let read = files.read(&[format!("projects/{key}/memory/MEMORY.md")]).unwrap();
        assert_eq!(BASE64.decode(read[0].data.as_bytes()).unwrap(), b"- [A](a.md)\n");
        for bad in [
            "settings.json",
            "skills/synced/x/SKILL.md",
            "projects/k/memory/../../../etc",
            "projects/k/s.jsonl",
            "skills/mine",
        ] {
            assert!(files.read(&[bad.to_string()]).is_err(), "{bad}");
        }

        let written = ClaudeFile {
            path: format!("projects/{key}/memory/b.md"),
            data: BASE64.encode(b"b"),
            mtime_ms: 1_700_000_000_000,
        };
        let mut settings = Map::new();
        settings.insert("attribution".into(), serde_json::json!({"commit": ""}));
        files.write(&[written], &settings).unwrap();
        assert_eq!(mtime_ms(&root.join(format!("projects/{key}/memory/b.md"))), 1_700_000_000_000);
        let saved: Value = serde_json::from_slice(&std::fs::read(root.join("settings.json")).unwrap()).unwrap();
        assert_eq!(saved["theme"], "dark");
        assert_eq!(saved["attribution"]["commit"], "");
        assert!(saved["enabledPlugins"]["p@m"].as_bool().unwrap());
        let mut plugin_key = Map::new();
        plugin_key.insert("enabledPlugins".into(), serde_json::json!({}));
        assert!(files.write(&[], &plugin_key).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
