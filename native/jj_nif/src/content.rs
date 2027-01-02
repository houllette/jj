//! Reads from a frozen repository. File bodies travel as acknowledged binary
//! chunks, never as a list of integers or a UTF-8 conversion.
use anyhow::{Context, Result, ensure};
use futures::{AsyncReadExt, StreamExt};
use jj_frontend::workspace_env::WorkspaceEnvironment;
use jj_lib::backend::{MergedTreeValue, Signature, TreeValue};
use jj_lib::commit::Commit;
use jj_lib::fileset::{self, FilesetDiagnostics};
use jj_lib::matchers::Matcher;
use jj_lib::object_id::ObjectId;
use jj_lib::repo::{ReadonlyRepo, Repo};
use jj_lib::repo_path::RepoPath;
use rustler::{Atom, NifMap, NifTaggedEnum};

use crate::job::{Job, Reject};
use crate::protocol::{Output, atoms};
use crate::query::commit_id;

#[derive(NifTaggedEnum)]
pub enum Read {
    Details(String),
    Entries(String, String),
    Entry(String, String),
    File(String, String, Side),
}

#[derive(NifTaggedEnum)]
pub enum Side {
    Resolved,
    Add(usize),
    Remove(usize),
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Person {
    name: String,
    email: String,
    timestamp: i64,
    offset: i32,
}

impl From<&Signature> for Person {
    fn from(s: &Signature) -> Self {
        Self {
            name: s.name.clone(),
            email: s.email.clone(),
            timestamp: s.timestamp.timestamp.0,
            offset: s.timestamp.tz_offset,
        }
    }
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Details {
    pub id: String,
    change: String,
    parents: Vec<String>,
    pub description: String,
    author: Person,
    committer: Person,
    signed: bool,
    conflict: bool,
    tree_ids: Vec<String>,
}

impl From<&Commit> for Details {
    fn from(c: &Commit) -> Self {
        Self {
            id: c.id().hex(),
            change: c.change_id().reverse_hex(),
            parents: c.parent_ids().iter().map(ObjectId::hex).collect(),
            description: c.description().to_owned(),
            author: c.author().into(),
            committer: c.committer().into(),
            signed: c.is_signed(),
            conflict: c.has_conflict(),
            tree_ids: c.tree().tree_ids().iter().map(ObjectId::hex).collect(),
        }
    }
}

type Item = (Atom, String, bool);
#[derive(NifMap)]
#[rustler(encode)]
pub struct Entry {
    path: String,
    resolved: Option<Item>,
    adds: Vec<Option<Item>>,
    removes: Vec<Option<Item>>,
}

fn item(value: &Option<TreeValue>) -> Option<Item> {
    Some(match value.as_ref()? {
        TreeValue::File { id, executable, .. } => (atoms::file(), id.hex(), *executable),
        TreeValue::Symlink(id) => (atoms::symlink(), id.hex(), false),
        TreeValue::GitSubmodule(id) => (atoms::submodule(), id.hex(), false),
        TreeValue::Tree(id) => (atoms::directory(), id.hex(), false),
    })
}

fn entry(path: &RepoPath, value: &MergedTreeValue) -> Result<Entry> {
    ensure!(!value.is_absent(), Reject(atoms::missing_path()));
    let path = path.as_internal_file_string().to_owned();
    let mut row = Entry {
        path,
        resolved: None,
        adds: vec![],
        removes: vec![],
    };
    if let Some(v) = value.as_resolved() {
        row.resolved = item(v);
    } else {
        row.adds = value.adds().map(item).collect();
        row.removes = value.removes().map(item).collect();
    }
    Ok(row)
}

pub fn selected(value: &MergedTreeValue, side: Side) -> Result<&Option<TreeValue>> {
    match side {
        Side::Resolved => value
            .as_resolved()
            .context(Reject(atoms::conflicted_path())),
        Side::Add(index) => value
            .adds()
            .nth(index)
            .context(Reject(atoms::invalid_selector())),
        Side::Remove(index) => value
            .removes()
            .nth(index)
            .context(Reject(atoms::invalid_selector())),
    }
}

pub fn path(raw: &str) -> Result<&RepoPath> {
    let p = RepoPath::from_internal_string(raw).context(Reject(atoms::invalid_path()))?;
    ensure!(
        !p.is_root()
            && !raw.contains('\0')
            && !raw
                .split('/')
                .any(|s| s.eq_ignore_ascii_case(".git") || s.eq_ignore_ascii_case(".jj")),
        Reject(atoms::invalid_path())
    );
    Ok(p)
}

pub fn matcher(env: &WorkspaceEnvironment, source: &str) -> Result<Box<dyn Matcher>> {
    let expr = fileset::parse(
        &mut FilesetDiagnostics::new(),
        source,
        &env.fileset_parse_context(),
    )
    .context(Reject(atoms::invalid_fileset()))?;
    Ok(expr.to_matcher())
}

pub async fn read(
    job: &Job,
    repo: &ReadonlyRepo,
    env: &WorkspaceEnvironment,
    request: Read,
) -> Result<Output> {
    let id = match &request {
        Read::Details(id) | Read::Entries(id, _) | Read::Entry(id, _) | Read::File(id, ..) => {
            commit_id(id)?
        }
    };
    let store = repo.store();
    let commit = store.get_commit_async(&id).await?;
    let mut budget = job.budget();
    match request {
        Read::Details(_) => {
            let details = Details::from(&commit);
            budget.record(&details)?;
            Ok(Output::Details(details))
        }
        Read::Entries(_, spec) => {
            let matcher = matcher(env, &spec)?;
            let mut entries = commit.tree().entries_matching(&*matcher);
            let mut rows = vec![];
            while let Some((p, v)) = entries.next().await {
                job.check()?;
                ensure!(
                    rows.len() < job.options.max_records,
                    Reject(atoms::output_limit())
                );
                let v = v?;
                budget.charge(p.as_internal_file_string().len() + v.iter().count() * 64)?;
                rows.push(entry(&p, &v)?);
            }
            Ok(Output::Entries(rows))
        }
        Read::Entry(_, raw) => {
            let p = path(&raw)?;
            let v = commit.tree().path_value(p).await?;
            budget.charge(raw.len() + v.iter().count() * 64)?;
            Ok(Output::Entries(vec![entry(p, &v)?]))
        }
        Read::File(_, raw, side) => {
            let p = path(&raw)?;
            let value = commit.tree().path_value(p).await?;
            let mut reader = match selected(&value, side)? {
                Some(TreeValue::File { id, .. }) => store.read_file(p, id).await?,
                Some(TreeValue::Symlink(id)) => Box::pin(futures::io::Cursor::new(
                    store.read_symlink(p, id).await?.into_bytes(),
                )),
                Some(_) => return Err(Reject(atoms::not_file()).into()),
                None => return Err(Reject(atoms::missing_path()).into()),
            };
            let mut buf = [0u8; 16384];
            let mut total = 0;
            loop {
                job.check()?;
                let n = reader.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                budget.charge(n)?;
                job.chunk(&buf[..n])?;
                total += n;
            }
            Ok(Output::Bytes(total))
        }
    }
}
