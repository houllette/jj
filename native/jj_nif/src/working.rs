//! Explicit working-copy effects. Observe changes under the working-copy
//! lock. A checkout never discards an unrecorded edit. A failed checkout
//! can follow a successful publication, which is reported to the caller.
use std::fs;
use std::path::Path;
use std::sync::Arc;

use anyhow::{Context, Result, ensure};
use futures::StreamExt;
use jj_lib::commit::Commit;
use jj_lib::default_backend_factories::default_working_copy_factory;
use jj_lib::matchers::EverythingMatcher;
use jj_lib::object_id::ObjectId;
use jj_lib::ref_name::WorkspaceName;
use jj_lib::repo::{ReadonlyRepo, Repo};
use jj_lib::transaction::Transaction;
use jj_lib::workspace::{DefaultWorkspaceLoaderFactory, Workspace, WorkspaceLoaderFactory};
use rustler::{NifMap, NifTaggedEnum};

use crate::job::{Job, Reject};
use crate::protocol::{Output, atoms};
use crate::{query, workspace, write};

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Work {
    Status,
    Snapshot(u64),
    Checkout(String, bool),
    Refresh,
    Add(String, String, String),
    Forget(String),
}

#[derive(Default, NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Status {
    name: String,
    operation: String,
    commit: String,
    stale: bool,
    changed: Vec<String>,
    untracked: Vec<String>,
}

async fn publish(
    job: &mut Job,
    tx: Transaction,
    description: &str,
    path: &Path,
) -> Result<Arc<ReadonlyRepo>> {
    job.check()?;
    let repo = tx.base_repo().clone();
    let loader = repo.loader();
    let after = if tx.repo().has_changes() {
        tx.write(description).await?.leave_unpublished()
    } else {
        repo.clone()
    };
    let _lock = write::publication_lock(job, path)?;
    write::verify(job, loader, repo.op_id()).await?;
    job.failure.phase = atoms::execute();
    if after.op_id() != repo.op_id() {
        job.failure.outcome = atoms::unknown();
        loader
            .op_heads_store()
            .update_op_heads(after.operation().parent_ids(), after.op_id())
            .await?;
        job.failure.outcome = atoms::applied();
    }
    job.failure.operation_id = Some(after.op_id().hex());
    job.failure.phase = atoms::after();
    Ok(after)
}

pub async fn run(job: &mut Job, pin: &str, work: Work) -> Result<Output> {
    let mut ws = workspace::open(&job.options)?;
    let op = workspace::operation(job, ws.repo_loader(), Some(pin)).await?;
    let repo = ws.load_at(&op).await?;
    let name = ws.workspace_name().to_owned();
    let path = ws.repo_path().to_owned();
    job.failure.phase = atoms::before();
    write::verify(job, ws.repo_loader(), op.id()).await?;
    let mut tx = repo.start_transaction();
    tx.set_workspace_name(&name);
    match work {
        Work::Add(directory, new, target) => {
            return add(job, &ws, tx, Path::new(&directory), &new, &target).await;
        }
        Work::Forget(value) => {
            let other = WorkspaceName::new(&value);
            ensure!(
                other.as_str() != name.as_str() && repo.view().get_wc_commit_id(other).is_some(),
                Reject(atoms::missing_workspace())
            );
            tx.repo_mut().remove_workspace(other).await?;
            tx.repo_mut().rebase_descendants().await?;
            let updated = publish(job, tx, "forget workspace", &path).await?;
            repo.loader().workspace_store().forget(&[other])?;
            return Ok(Output::Written(updated.op_id().hex()));
        }
        _ => {}
    }
    let desired = repo
        .view()
        .get_wc_commit_id(&name)
        .context(Reject(atoms::missing_workspace()))?;
    let old = repo.store().get_commit_async(desired).await?;
    let immutable = workspace::environment(&ws)?
        .resolve_immutable_expression(repo.as_ref(), false)
        .await?;
    let mut locked = ws.start_working_copy_mutation().await?;
    let original = locked.locked_wc().old_tree().clone();
    let mut opts = workspace::snapshot_options(&repo)?;
    if let Work::Snapshot(bytes) = work {
        opts.max_new_file_size = bytes;
    }
    job.check()?;
    let (actual, stats) = locked.locked_wc().snapshot(&opts).await?;
    ensure!(
        stats.invalid_utf8_paths.is_empty(),
        Reject(atoms::unsupported_path_encoding())
    );
    let mut status = Status {
        name: name.as_str().to_owned(),
        operation: repo.op_id().hex(),
        commit: old.id().hex(),
        stale: original.tree_ids_and_labels() != old.tree().tree_ids_and_labels(),
        ..Status::default()
    };
    let mut budget = job.budget();
    for p in stats.untracked_paths.keys() {
        ensure!(
            status.untracked.len() < job.options.max_records,
            Reject(atoms::output_limit())
        );
        let p = p.as_internal_file_string();
        budget.charge(p.len())?;
        status.untracked.push(p.to_owned());
    }
    let mut changes = original.diff(&actual, &EverythingMatcher);
    while let Some(item) = changes.next().await {
        job.check()?;
        item.values?;
        ensure!(
            status.changed.len() + status.untracked.len() < job.options.max_records,
            Reject(atoms::output_limit())
        );
        let p = item.path.as_internal_file_string();
        budget.charge(p.len())?;
        status.changed.push(p.to_owned());
    }
    drop(changes);
    job.budget().record(&status)?;
    if matches!(work, Work::Status) {
        return Ok(Output::Status(status));
    }
    ensure!(
        !status.stale || matches!(work, Work::Refresh),
        Reject(atoms::stale_workspace())
    );
    let snapshot = matches!(work, Work::Snapshot(_));
    ensure!(
        snapshot || (status.changed.is_empty() && status.untracked.is_empty()),
        Reject(atoms::dirty_workspace())
    );
    let (commit, description) = match work {
        Work::Snapshot(_) if !status.changed.is_empty() => {
            tx.set_is_snapshot(true);
            let commit =
                if immutable.clone().evaluate(repo.as_ref())?.containing_fn()(desired).await? {
                    tx.repo_mut()
                        .new_commit(vec![desired.clone()], actual)
                        .write()
                        .await?
                } else {
                    tx.repo_mut()
                        .rewrite_commit(&old)
                        .await
                        .set_tree(actual)
                        .write()
                        .await?
                };
            tx.repo_mut()
                .set_wc_commit(name.clone(), commit.id().clone())?;
            tx.repo_mut()
                .rebase_descendants_with_options(&immutable, &Default::default(), |_, _| {})
                .await?;
            (commit, "snapshot working copy")
        }
        Work::Checkout(id, edit) => {
            let target = repo
                .store()
                .get_commit_async(&query::commit_id(&id)?)
                .await?;
            let commit = if edit {
                crate::action::mutable(tx.repo(), &immutable, target.id()).await?;
                tx.repo_mut().edit(name, &target).await?;
                target
            } else {
                tx.repo_mut().check_out(name, &target).await?
            };
            tx.repo_mut().rebase_descendants().await?;
            (commit, "check out revision")
        }
        _ => (old, "refresh workspace"),
    };
    let updated = publish(job, tx, description, &path).await?;
    status.commit = commit.id().hex();
    status.operation = updated.op_id().hex();
    status.stale = false;
    if !snapshot {
        // File updates are not rolled back if interrupted.
        if updated.op_id() == repo.op_id() {
            job.failure.outcome = atoms::unknown();
        }
        let stats = locked.locked_wc().check_out(&commit).await?;
        ensure!(
            stats.skipped_files == 0,
            Reject(atoms::checkout_incomplete())
        );
    }
    locked.finish(updated.op_id().clone()).await?;
    if !snapshot {
        job.failure.outcome = atoms::applied();
    }
    Ok(Output::Status(status))
}

// Workspace::init_workspace_with_existing_repo publishes an intermediate
// checkout at root. Initialize the same on-disk format with jj's factory
// and publish just the requested checkout under the normal parent guard.
async fn add(
    job: &mut Job,
    ws: &Workspace,
    mut tx: Transaction,
    dir: &Path,
    new: &str,
    target: &str,
) -> Result<Output> {
    let name = WorkspaceName::new(new);
    let repo = tx.base_repo().clone();
    ensure!(
        repo.view().get_wc_commit_id(name).is_none(),
        Reject(atoms::unsafe_destination())
    );
    let parent = repo
        .store()
        .get_commit_async(&query::commit_id(target)?)
        .await?;
    let commit: Commit = tx.repo_mut().check_out(name.to_owned(), &parent).await?;
    let base = dir
        .parent()
        .context(Reject(atoms::unsafe_destination()))?
        .canonicalize()
        .context(Reject(atoms::unsafe_destination()))?;
    // Resolve the parent first, including symlinks. A different workspace
    // sharing this store must never become part of a user's checkout.
    let store = ws.repo_path().canonicalize()?;
    let nested = base.ancestors().any(|dir| {
        DefaultWorkspaceLoaderFactory
            .create(dir)
            .is_ok_and(|loader| loader.repo_path() == store)
    });
    ensure!(
        !nested
            && !base.starts_with(ws.workspace_root())
            && !base.starts_with(ws.repo_path())
            && !base.starts_with(Path::new(job.options.git_dir.as_deref().unwrap_or(""))),
        Reject(atoms::unsafe_destination())
    );
    job.check()?;
    fs::create_dir(dir).context(Reject(atoms::unsafe_destination()))?;
    job.failure.outcome = atoms::unknown();
    let root = dir.canonicalize()?;
    let jj = root.join(".jj");
    let state = jj.join("working_copy");
    fs::create_dir(&jj)?;
    fs::create_dir(&state)?;
    fs::write(
        jj.join("repo"),
        store
            .to_str()
            .context(Reject(atoms::unsupported_path_encoding()))?,
    )?;
    let wc = default_working_copy_factory().init_working_copy(
        repo.store().clone(),
        root.clone(),
        state.clone(),
        repo.op_id().clone(),
        name.to_owned(),
        repo.settings(),
    )?;
    fs::write(state.join("type"), wc.name())?;
    let mut new_ws = Workspace::new(&root, store, wc, ws.repo_loader().clone())?;
    let updated = publish(job, tx, "add workspace", ws.repo_path()).await?;
    repo.loader().workspace_store().add(name, &root)?;
    let stats = new_ws
        .check_out(updated.op_id().clone(), None, &commit)
        .await?;
    ensure!(
        stats.skipped_files == 0,
        Reject(atoms::checkout_incomplete())
    );
    Ok(Output::Written(updated.op_id().hex()))
}
