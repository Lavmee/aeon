//! What the daemon reads of a git repository from its files, without running git: the folder git
//! keeps it in, and the branch checked out. Claude Code writes a session's branch into its
//! transcript; another agent's sessions are only folders, read here.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// How long a folder's branch is taken as read: the session list is built again on every change
/// of any session, and a branch switched shows by the next look after this.
const FRESH: Duration = Duration::from_secs(10);

/// The folder git keeps the repository checked out at `dir` in: its `.git`, or for a worktree
/// the folder its `.git` file points to.
pub fn git_dir(dir: &Path) -> Option<PathBuf> {
    let dot = dir.join(".git");
    if dot.is_dir() {
        return Some(dot);
    }
    let pointer = std::fs::read_to_string(&dot).ok()?;
    let gitdir = PathBuf::from(pointer.trim().strip_prefix("gitdir:")?.trim());
    Some(if gitdir.is_relative() { dir.join(gitdir) } else { gitdir })
}

/// The folder a worktree's repository shares with its other worktrees (its config, its refs):
/// the repository's own `.git`.
pub fn common_dir(git_dir: &Path) -> PathBuf {
    std::fs::read_to_string(git_dir.join("commondir")).ok().map_or(git_dir.to_path_buf(), |c| git_dir.join(c.trim()))
}

/// The branch checked out in the repository `dir` is in; none on a detached head, and outside a
/// repository.
pub fn branch(dir: &Path) -> Option<String> {
    // A worktree's HEAD is its own, in its git folder.
    let head = std::fs::read_to_string(dir.ancestors().find_map(git_dir)?.join("HEAD")).ok()?;
    let name = head.trim().strip_prefix("ref:")?.trim().strip_prefix("refs/heads/")?;
    (!name.is_empty()).then(|| name.to_string())
}

/// Folders' branches, each read at most once in `FRESH`.
#[derive(Default)]
pub struct Branches {
    read: Mutex<HashMap<PathBuf, (Instant, Option<String>)>>,
}

impl Branches {
    /// The branch checked out in the repository `dir` is in, as read at most `FRESH` ago.
    pub fn of(&self, dir: &Path) -> Option<String> {
        if let Some((at, branch)) = self.read.lock().unwrap().get(dir)
            && at.elapsed() < FRESH
        {
            return branch.clone();
        }
        let branch = branch(dir);
        self.read.lock().unwrap().insert(dir.to_path_buf(), (Instant::now(), branch.clone()));
        branch
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_branch_of_a_clone_a_worktree_and_a_folder_inside() {
        let dir = std::env::temp_dir().join(format!("aeon-git-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let repo = dir.join("repo");
        std::fs::create_dir_all(repo.join(".git/worktrees/fix")).unwrap();
        std::fs::create_dir_all(repo.join("src/app")).unwrap();
        std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/feature/agents\n").unwrap();
        assert_eq!(branch(&repo).as_deref(), Some("feature/agents"));
        assert_eq!(branch(&repo.join("src/app")).as_deref(), Some("feature/agents"), "as git finds it from inside");

        // A worktree has a HEAD of its own, where its `.git` file points.
        let worktree = dir.join("fix");
        std::fs::create_dir_all(&worktree).unwrap();
        std::fs::write(worktree.join(".git"), "gitdir: ../repo/.git/worktrees/fix\n").unwrap();
        std::fs::write(repo.join(".git/worktrees/fix/HEAD"), "ref: refs/heads/fix-login\n").unwrap();
        std::fs::write(repo.join(".git/worktrees/fix/commondir"), "../..\n").unwrap();
        assert_eq!(branch(&worktree).as_deref(), Some("fix-login"));
        assert_eq!(
            common_dir(&git_dir(&worktree).unwrap()).canonicalize().unwrap(),
            repo.join(".git").canonicalize().unwrap()
        );

        std::fs::write(repo.join(".git/HEAD"), "4b825dc642cb6eb9a060e54bf8d69288fbee4904\n").unwrap();
        assert_eq!(branch(&repo), None, "a detached head is on no branch");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_branch_read_lately_is_not_read_again() {
        let dir = std::env::temp_dir().join(format!("aeon-git-cache-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join(".git")).unwrap();
        std::fs::write(dir.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        let branches = Branches::default();
        assert_eq!(branches.of(&dir).as_deref(), Some("main"));
        std::fs::write(dir.join(".git/HEAD"), "ref: refs/heads/next\n").unwrap();
        assert_eq!(branches.of(&dir).as_deref(), Some("main"), "kept for a while: the list is built often");
        branches.read.lock().unwrap().get_mut(&dir).unwrap().0 -= FRESH;
        assert_eq!(branches.of(&dir).as_deref(), Some("next"));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
