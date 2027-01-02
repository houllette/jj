//! Native, single-publication edit plans. All selectors from the original
//! graph have already been pinned. Step references can only point backwards.
use std::collections::{HashMap, HashSet};

use anyhow::{Context, Result, ensure};
use jj_lib::backend::{CommitId, CopyId, TreeValue};
use jj_lib::commit::Commit;
use jj_lib::merged_tree::MergedTree;
use jj_lib::merged_tree_builder::MergedTreeBuilder;
use jj_lib::object_id::ObjectId;
use jj_lib::op_store::RefTarget;
use jj_lib::ref_name::RefName;
use jj_lib::repo::{MutableRepo, Repo};
use jj_lib::revset::ResolvedRevsetExpression;
use jj_lib::rewrite::{self, RebasedCommit};
use rustler::{Binary, Decoder, NifMap, NifTaggedEnum, Term};
use std::sync::Arc;

use crate::content::{self, Side};
use crate::job::{Job, Reject};
use crate::protocol::atoms;
use crate::query::commit_id;

pub struct Bytes(pub Vec<u8>);
impl<'a> Decoder<'a> for Bytes {
    fn decode(term: Term<'a>) -> rustler::NifResult<Self> {
        Ok(Self(Binary::decode(term)?.as_slice().to_vec()))
    }
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Edit {
    Put(String, Bytes, Option<bool>),
    Symlink(String, String),
    Submodule(String, String),
    Delete(String),
    Chmod(String, bool),
    Take(String, Side),
}

impl Edit {
    fn name(&self) -> &str {
        match self {
            Self::Put(p, ..)
            | Self::Symlink(p, _)
            | Self::Delete(p)
            | Self::Chmod(p, _)
            | Self::Submodule(p, _)
            | Self::Take(p, _) => p,
        }
    }
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Target {
    Id(String),
    Step(usize),
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Step {
    Create(Vec<Target>, Vec<Edit>, String),
    Rewrite(String, Vec<Edit>, Option<String>, bool),
    Bookmark(String, Target),
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Created {
    pub id: String,
    pub change: String,
    pub parents: Vec<String>,
    pub conflict: bool,
}

#[derive(Default, NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Report {
    pub changes: Vec<Created>,
    pub skipped: Vec<(String, String)>,
    pub mapping: Vec<(String, Vec<String>)>,
}

impl Report {
    // Some jj-lib transforms internally rebase more revisions than their
    // immediate return value lists. Use recorded predecessors for those.
    pub fn include_predecessors(&mut self, op: &jj_lib::operation::Operation) {
        let mut missing = std::collections::BTreeMap::<String, Vec<String>>::new();
        let known: HashSet<_> = self.mapping.iter().map(|(id, _)| id.as_str()).collect();
        if let Some(map) = &op.store_operation().commit_predecessors {
            for (new, parents) in map {
                for old in parents {
                    let key = old.hex();
                    if !known.contains(key.as_str()) {
                        missing.entry(key).or_default().push(new.hex());
                    }
                }
            }
        }
        self.mapping.extend(missing);
    }

    pub fn add(&mut self, c: &Commit) {
        self.changes.push(Created {
            id: c.id().hex(),
            change: c.change_id().reverse_hex(),
            parents: c.parent_ids().iter().map(ObjectId::hex).collect(),
            conflict: c.has_conflict(),
        });
    }
    pub fn record_rebase(&mut self, old: Commit, new: RebasedCommit) {
        let targets = match new {
            RebasedCommit::Rewritten(commit) => vec![commit.id().hex()],
            RebasedCommit::Abandoned { .. } => vec![],
        };
        self.mapping.push((old.id().hex(), targets));
    }
    fn target(&self, t: Target, successors: &HashMap<String, String>) -> Result<CommitId> {
        match t {
            Target::Id(raw) => commit_id(successors.get(&raw).unwrap_or(&raw)),
            Target::Step(i) => commit_id(
                &self
                    .changes
                    .get(i)
                    .context(Reject(atoms::invalid_selector()))?
                    .id,
            ),
        }
    }
}

async fn edit_tree(
    job: &Job,
    repo: &dyn Repo,
    tree: MergedTree,
    edits: Vec<Edit>,
    resolve: bool,
) -> Result<MergedTree> {
    if edits.is_empty() {
        return Ok(tree);
    }
    let mut builder = MergedTreeBuilder::new(tree.clone());
    let mut seen = HashSet::new();
    let store = repo.store();
    for edit in edits {
        job.check()?;
        let p = content::path(edit.name())?.to_owned();
        ensure!(seen.insert(p.clone()), Reject(atoms::invalid_path()));
        let mut parent = p.parent();
        while let Some(dir) = parent {
            if dir.is_root() {
                break;
            }
            let v = tree.path_value(dir).await?;
            ensure!(
                v.is_absent() || matches!(v.as_resolved(), Some(Some(TreeValue::Tree(_)))),
                Reject(atoms::invalid_path())
            );
            parent = dir.parent();
        }
        let current = tree.path_value(&p).await?;
        ensure!(
            !matches!(current.as_resolved(), Some(Some(TreeValue::Tree(_)))),
            Reject(atoms::not_file())
        );
        if resolve {
            ensure!(!current.is_resolved(), Reject(atoms::not_conflicted()));
        } else {
            ensure!(current.is_resolved(), Reject(atoms::conflicted_path()));
        }
        let value = match edit {
            Edit::Put(_, bytes, mode) => {
                let flag = matches!(
                    current.as_resolved(),
                    Some(Some(TreeValue::File {
                        executable: true,
                        ..
                    }))
                );
                let id = store.write_file(&p, &mut bytes.0.as_slice()).await?;
                Some(TreeValue::File {
                    id,
                    executable: mode.unwrap_or(flag),
                    copy_id: CopyId::placeholder(),
                })
            }
            Edit::Delete(_) => {
                ensure!(!current.is_absent(), Reject(atoms::missing_path()));
                None
            }
            Edit::Chmod(_, flag) => {
                let Some(Some(TreeValue::File { id, copy_id, .. })) = current.as_resolved() else {
                    return Err(Reject(atoms::not_file()).into());
                };
                Some(TreeValue::File {
                    id: id.clone(),
                    copy_id: copy_id.clone(),
                    executable: flag,
                })
            }
            Edit::Symlink(_, to) => Some(TreeValue::Symlink(store.write_symlink(&p, &to).await?)),
            Edit::Submodule(_, id) => Some(TreeValue::GitSubmodule(commit_id(&id)?)),
            Edit::Take(_, side) => {
                ensure!(resolve, Reject(atoms::not_conflicted()));
                content::selected(&current, side)?.clone()
            }
        };
        builder.set_or_remove(p, value);
    }
    // Prevent an edit of a leaf and another underneath it in the same
    // plan from silently discarding one of the caller's writes.
    for p in &seen {
        let mut parent = p.parent();
        while let Some(dir) = parent {
            ensure!(!seen.contains(dir), Reject(atoms::invalid_path()));
            parent = dir.parent();
        }
    }
    Ok(builder.write_tree().await?)
}

pub async fn mutable(
    repo: &MutableRepo,
    immutable: &Arc<ResolvedRevsetExpression>,
    id: &CommitId,
) -> Result<Commit> {
    ensure!(
        id != repo.store().root_commit_id()
            && !immutable
                .clone()
                .evaluate(repo.base_repo().as_ref())?
                .containing_fn()(id)
            .await?,
        Reject(atoms::immutable_revision())
    );
    let commit = repo.store().get_commit_async(id).await?;
    let targets = repo
        .base_repo()
        .resolve_change_id(commit.change_id())
        .await?;
    ensure!(
        targets.is_some_and(|t| t.has_visible(id) && !t.is_divergent()),
        Reject(atoms::ambiguous_revision())
    );
    Ok(commit)
}

pub async fn apply(
    job: &Job,
    repo: &mut MutableRepo,
    immutable: &Arc<ResolvedRevsetExpression>,
    steps: Vec<Step>,
) -> Result<Report> {
    let mut report = Report::default();
    let mut successors = HashMap::<String, String>::new();
    for step in steps {
        job.check()?;
        match step {
            Step::Create(parents, edits, message) => {
                let mut ids = vec![];
                let mut commits = vec![];
                for target in parents {
                    let id = report.target(target, &successors)?;
                    ensure!(!ids.contains(&id), Reject(atoms::invalid_selector()));
                    commits.push(repo.store().get_commit_async(&id).await?);
                    ids.push(id);
                }
                ensure!(
                    !ids.is_empty()
                        && !(ids.len() > 1 && ids.contains(repo.store().root_commit_id())),
                    Reject(atoms::invalid_selector())
                );
                let base = rewrite::merge_commit_trees(repo, &commits).await?;
                let tree = edit_tree(job, repo, base, edits, false).await?;
                let new = repo
                    .new_commit(ids, tree)
                    .set_description(message)
                    .write()
                    .await?;
                report.add(&new);
            }
            Step::Rewrite(raw, edits, description, resolve) => {
                let old = mutable(repo, immutable, &commit_id(&raw)?).await?;
                let tree = edit_tree(job, repo, old.tree(), edits, resolve).await?;
                let message = description.as_deref().unwrap_or(old.description());
                let new = if old.tree().tree_ids_and_labels() == tree.tree_ids_and_labels()
                    && message == old.description()
                {
                    old.clone()
                } else {
                    repo.rewrite_commit(&old)
                        .await
                        .set_tree(tree)
                        .set_description(message)
                        .write()
                        .await?
                };
                report.mapping.push((old.id().hex(), vec![new.id().hex()]));
                report.add(&new);
                // Resolve later inputs against the initial view, then follow
                // the rewritten lineage. Otherwise jj will rebase freshly
                // created changes too, invalidating their returned IDs.
                repo.rebase_descendants_with_options(
                    immutable,
                    &rewrite::RebaseOptions::default(),
                    |old, new| report.record_rebase(old, new),
                )
                .await?;
                for (previous, targets) in &report.mapping {
                    let [next] = targets.as_slice() else {
                        anyhow::bail!("unexpected abandonment in edit plan");
                    };
                    successors.insert(previous.clone(), next.clone());
                }
            }
            Step::Bookmark(name, target) => {
                let name = RefName::new(&name);
                let id = report.target(target, &successors)?;
                let old = repo.get_local_bookmark(name);
                if old.is_present() {
                    let previous = old
                        .as_normal()
                        .context(Reject(atoms::ambiguous_revision()))?;
                    ensure!(
                        repo.index().is_ancestor(previous, &id).await?,
                        Reject(atoms::not_fast_forward())
                    );
                }
                repo.set_local_bookmark_target(name, RefTarget::normal(id));
            }
        }
    }
    Ok(report)
}
