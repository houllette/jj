//! Non-interactive rewrites. Selection is performed at the pinned operation.
//! Split keeps the logical identity on the tip, so bookmarks and children
//! continue to see the original complete tree.
use std::collections::HashMap;
use std::sync::Arc;

use anyhow::{Context, Result, ensure};
use jj_frontend::workspace_env::WorkspaceEnvironment;
use jj_lib::absorb::{self, AbsorbSource};
use jj_lib::commit::Commit;
use jj_lib::object_id::ObjectId;
use jj_lib::repo::{MutableRepo, Repo};
use jj_lib::revset::ResolvedRevsetExpression;
use jj_lib::rewrite::{self, CommitWithSelection};
use rustler::NifTaggedEnum;

use crate::action::{Report, mutable};
use crate::content::matcher;
use crate::job::{Job, Reject};
use crate::protocol::atoms;
use crate::query::commit_id;

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Transform {
    Duplicate(Option<String>, Option<String>),
    Split(String, String, Option<String>),
    Squash(Option<String>, Option<String>),
    Absorb(String, Option<Vec<String>>),
    Abandon,
}

pub async fn run(
    job: &Job,
    repo: &mut MutableRepo,
    env: &WorkspaceEnvironment,
    immutable: &Arc<ResolvedRevsetExpression>,
    source: &str,
    action: Transform,
) -> Result<(Report, &'static str)> {
    let id = commit_id(source)?;
    let mut report = Report::default();
    if let Transform::Duplicate(onto, description) = action {
        ensure!(
            &id != repo.store().root_commit_id(),
            Reject(atoms::invalid_selector())
        );
        let mut messages = HashMap::new();
        if let Some(text) = description {
            messages.insert(id.clone(), text);
        }
        let targets = std::slice::from_ref(&id);
        let stats = match onto {
            None => rewrite::duplicate_commits_onto_parents(repo, targets, &messages).await?,
            Some(dest) => {
                rewrite::duplicate_commits(repo, targets, &messages, &[commit_id(&dest)?], &[])
                    .await?
            }
        };
        let new = stats
            .duplicated_commits
            .get(&id)
            .context("missing duplicate")?;
        report.add(new);
        report.mapping.push((id.hex(), vec![new.id().hex()]));
        return Ok((report, "duplicate commit"));
    }
    let old = mutable(repo, immutable, &id).await?;
    let message = match action {
        Transform::Abandon => {
            repo.record_abandoned_commit(&old);
            report.mapping.push((id.hex(), vec![]));
            "abandon commit"
        }
        Transform::Split(paths, first, second) => {
            let parent = old.parent_tree(repo.index()).await?;
            let files = matcher(env, &paths)?;
            let selected = rewrite::restore_tree(
                &old.tree(),
                &parent,
                "split".into(),
                "parents".into(),
                &*files,
            )
            .await?;
            ensure!(
                selected.tree_ids() != parent.tree_ids() && selected.tree_ids() != old.tree_ids(),
                Reject(atoms::empty_selection())
            );
            job.check()?;
            let first = repo
                .rewrite_commit(&old)
                .await
                .clear_rewrite_source()
                .generate_new_change_id()
                .set_tree(selected)
                .set_description(first)
                .write()
                .await?;
            let second = repo
                .rewrite_commit(&old)
                .await
                .set_parents(vec![first.id().clone()])
                .set_description(second.as_deref().unwrap_or(old.description()))
                .write()
                .await?;
            report.add(&first);
            report.add(&second);
            report
                .mapping
                .push((id.hex(), vec![first.id().hex(), second.id().hex()]));
            "split commit"
        }
        Transform::Squash(into, description) => {
            let dest = match (into, old.parent_ids()) {
                (Some(raw), _) => commit_id(&raw)?,
                (None, [parent]) => parent.clone(),
                _ => return Err(Reject(atoms::invalid_selector()).into()),
            };
            ensure!(
                dest != id && repo.index().is_ancestor(&dest, &id).await?,
                Reject(atoms::invalid_selector())
            );
            let destination = mutable(repo, immutable, &dest).await?;
            let source = CommitWithSelection {
                commit: old.clone(),
                selected_tree: old.tree(),
                parent_tree: old.parent_tree(repo.index()).await?,
            };
            let result = rewrite::squash_commits(repo, &[source], &destination, false)
                .await?
                .context(Reject(atoms::empty_selection()))?;
            let msg = description.unwrap_or_else(|| combine(&destination, &old));
            let new = result.commit_builder.set_description(msg).write().await?;
            report.add(&new);
            for previous in [id, dest] {
                report.mapping.push((previous.hex(), vec![new.id().hex()]));
            }
            "squash commits"
        }
        Transform::Absorb(paths, into) => {
            let files = matcher(env, &paths)?;
            let targets = match into {
                Some(targets) => {
                    let mut ids = vec![];
                    for raw in targets {
                        let target = commit_id(&raw)?;
                        ensure!(
                            target != id && repo.index().is_ancestor(&target, &id).await?,
                            Reject(atoms::invalid_selector())
                        );
                        mutable(repo, immutable, &target).await?;
                        ids.push(target);
                    }
                    ResolvedRevsetExpression::commits(ids)
                }
                None => immutable.negated(),
            };
            let source = AbsorbSource::from_commit(repo, old).await?;
            let selected = absorb::split_hunks_to_trees(repo, &source, &targets, &*files).await?;
            for target in selected.target_commits.keys() {
                job.check()?;
                mutable(repo, immutable, target).await?;
            }
            report.skipped = selected
                .skipped_paths
                .into_iter()
                .map(|(p, reason)| (p.as_internal_file_string().to_owned(), reason))
                .collect();
            let stats = absorb::absorb_hunks(repo, &source, selected.target_commits).await?;
            for c in &stats.rewritten_destinations {
                report.add(c);
            }
            if let Some(c) = stats.rewritten_source {
                report.add(&c);
            }
            "absorb changes"
        }
        Transform::Duplicate(..) => unreachable!(),
    };
    Ok((report, message))
}

fn combine(dest: &Commit, source: &Commit) -> String {
    [dest.description(), source.description()]
        .into_iter()
        .map(str::trim_end)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n")
}
