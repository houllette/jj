//! All public selection and export policy lives in Elixir. These transactions
//! are based on a single pinned parent, with a final check under jj's lock.
use anyhow::{Result, ensure};
use jj_lib::git;
use jj_lib::lock::FileLock;
use jj_lib::object_id::ObjectId;
use jj_lib::op_store::{OperationId, RefTarget};
use jj_lib::ref_name::RefName;
use jj_lib::repo::{MutableRepo, RepoLoader};
use jj_lib::rewrite::{self, MoveCommitsLocation, MoveCommitsTarget, RebaseOptions};

use crate::job::{Job, Reject};
use crate::protocol::{Output, Selection, Write, atoms};
use crate::query::commit_id;
use crate::workspace;

// The workspace verifier only accepts simple_op_heads_store. Take the same
// advisory lock as that store, with cancellation points during contention.
pub fn publication_lock(job: &Job, repo_path: &std::path::Path) -> Result<FileLock> {
    let path = repo_path.join("op_heads/heads/lock");
    loop {
        job.check()?;
        if let Some(lock) = FileLock::try_lock(path.clone())? {
            return Ok(lock);
        }
        std::thread::sleep(std::time::Duration::from_millis(2));
    }
}

pub async fn verify(job: &mut Job, loader: &RepoLoader, expected: &OperationId) -> Result<()> {
    let current = workspace::head(job, loader).await?;
    if current != *expected {
        job.failure.phase = atoms::before();
        job.failure.operation_id = Some(current.hex());
        return Err(Reject(atoms::stale_operation()).into());
    }
    job.check()
}

async fn rebase(
    repo: &mut MutableRepo,
    mode: Selection,
    ids: Vec<String>,
    onto: &str,
) -> Result<()> {
    let mut ids = ids
        .iter()
        .map(|id| commit_id(id))
        .collect::<Result<Vec<_>>>()?;
    ensure!(!ids.is_empty(), "empty rebase selection");
    let target = match mode {
        Selection::Root => MoveCommitsTarget::Roots(ids),
        Selection::Exact => {
            // The Elixir plan is parents first. move_commits expects children first.
            ids.reverse();
            MoveCommitsTarget::Commits(ids)
        }
    };
    let location = MoveCommitsLocation {
        target,
        new_parent_ids: vec![commit_id(onto)?],
        new_child_ids: vec![],
    };
    let stats = rewrite::move_commits(repo, &location, &RebaseOptions::default()).await?;
    ensure!(
        stats.num_abandoned_empty == 0,
        "empty commit unexpectedly abandoned"
    );
    Ok(())
}

pub async fn mutate(job: &mut Job, pin: &str, request: Write) -> Result<Output> {
    let ws = workspace::open(&job.options)?;
    let loader = ws.repo_loader();
    let expected = workspace::op_id(pin)?;
    let op = loader.load_operation(&expected).await?;
    let repo = loader.load_at(&op).await?;
    let immutable = workspace::environment(&ws)?
        .resolve_immutable_expression(repo.as_ref(), false)
        .await?;
    let mut tx = repo.start_transaction();
    tx.set_workspace_name(ws.workspace_name());
    let heads = loader.op_heads_store();
    // Export can change ordinary Git refs before a jj operation exists.
    // Hold the head lock through both stages in this case.
    let exporting = matches!(request, Write::ExportRefs | Write::ExportSelected(_, _));
    let mut lock = if exporting {
        Some(publication_lock(job, ws.repo_path())?)
    } else {
        None
    };
    verify(job, loader, &expected).await?;
    let mut report = None;
    let mut partial = false;
    let description = match request {
        Write::Transform(source, action) => {
            let (res, description) = crate::transform::run(
                job,
                tx.repo_mut(),
                &workspace::environment(&ws)?,
                &immutable,
                &source,
                action,
            )
            .await?;
            report = Some(res);
            description
        }
        Write::History(request) => crate::history::restore(&mut tx, request).await?,
        Write::Batch(steps) => {
            job.failure.phase = atoms::before();
            report = Some(crate::action::apply(job, tx.repo_mut(), &immutable, steps).await?);
            "apply change plan"
        }
        Write::Fetched(remote, names, tags, track) => {
            crate::refs::fetched(job, tx.repo_mut(), &remote, &names, &tags, track).await?;
            "import selected remote refs"
        }
        Write::ImportRefs => {
            let stats = git::import_refs(tx.repo_mut(), &workspace::import_options(false)).await?;
            ensure!(stats.failed_ref_names.is_empty(), "incomplete Git import");
            "import git refs"
        }
        Write::ExportRefs => {
            job.failure.outcome = atoms::unknown();
            let stats = git::export_refs(tx.repo_mut())?;
            partial = !stats.failed_bookmarks.is_empty() || !stats.failed_tags.is_empty();
            "export git refs"
        }
        Write::ExportSelected(names, tags) => {
            let names: std::collections::HashSet<_> = names.into_iter().collect();
            let tags: std::collections::HashSet<_> = tags.into_iter().collect();
            job.failure.outcome = atoms::unknown();
            let stats = git::export_some_refs(tx.repo_mut(), |kind, symbol| {
                symbol.remote == git::REMOTE_NAME_FOR_LOCAL_GIT_REPO
                    && match kind {
                        git::GitRefKind::Bookmark => names.contains(symbol.name.as_str()),
                        git::GitRefKind::Tag => tags.contains(symbol.name.as_str()),
                    }
            })?;
            partial = !stats.failed_bookmarks.is_empty() || !stats.failed_tags.is_empty();
            "export selected git refs"
        }
        Write::Reference(tag, name, edit) => {
            crate::refs::edit(tx.repo_mut(), tag, &name, edit).await?;
            if tag { "edit tag" } else { "edit bookmark" }
        }
        Write::BookmarkSet(name, target) => {
            tx.repo_mut().set_local_bookmark_target(
                RefName::new(&name),
                RefTarget::normal(commit_id(&target)?),
            );
            "set bookmark"
        }
        Write::Rebase(mode, ids, onto) => {
            rebase(tx.repo_mut(), mode, ids, &onto).await?;
            "rebase commits"
        }
    };

    job.check()?;
    tx.repo_mut()
        .rebase_descendants_with_options(&immutable, &RebaseOptions::default(), |old, new| {
            if let Some(report) = &mut report {
                report.record_rebase(old, new);
            }
        })
        .await?;
    if let Some(report) = &report {
        ensure!(
            report.changes.len().max(report.mapping.len()) <= job.options.max_records,
            Reject(atoms::output_limit())
        );
        job.budget().record(report)?;
    }
    job.failure.phase = atoms::execute();
    let result = if tx.repo().has_changes() {
        let pending = tx.write(description).await?.leave_unpublished();
        if let Some(r) = &mut report {
            r.include_predecessors(pending.operation());
            ensure!(
                r.mapping.len().max(r.skipped.len()) <= job.options.max_records,
                Reject(atoms::output_limit())
            );
            job.budget().record(r)?;
        }
        if lock.is_none() {
            lock = Some(publication_lock(job, ws.repo_path())?);
        }
        verify(job, loader, &expected).await?;
        // Same update as UnpublishedOperation::publish, without taking
        // the lock a second time between checking and advancing the head.
        job.failure.outcome = atoms::unknown();
        heads
            .update_op_heads(pending.operation().parent_ids(), pending.op_id())
            .await?;
        job.failure.outcome = atoms::applied();
        pending.op_id().hex()
    } else {
        verify(job, loader, &expected).await?;
        expected.hex()
    };
    drop(lock);
    job.failure.phase = atoms::after();
    job.failure.operation_id = Some(result.clone());
    ensure!(!partial, Reject(atoms::export_incomplete()));
    Ok(match report {
        Some(r) => Output::Transaction((result, r)),
        None => Output::Written(result),
    })
}
