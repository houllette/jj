//! Read-only operation and change history. Undo and restore publish new
//! operations. They never reset the underlying Git refs or overwrite files.
use anyhow::{Result, ensure};
use futures::{StreamExt, pin_mut};
use jj_lib::backend::ChangeId;
use jj_lib::object_id::ObjectId;
use jj_lib::operation::Operation;
use jj_lib::repo::{ReadonlyRepo, Repo};
use jj_lib::transaction::Transaction;
use jj_lib::{evolution, op_walk};
use rustler::{NifMap, NifTaggedEnum};
use std::slice;
use std::sync::Arc;

use crate::content::Details;
use crate::job::{Job, Reject};
use crate::protocol::{Output, atoms};
use crate::{query, workspace, write};

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Record {
    id: String,
    parents: Vec<String>,
    description: String,
    user: String,
    hostname: String,
    workspace: Option<String>,
    snapshot: bool,
    start: i64,
    end: i64,
}

impl From<&Operation> for Record {
    fn from(op: &Operation) -> Self {
        let md = op.metadata();
        Self {
            id: op.id().hex(),
            parents: op.parent_ids().iter().map(ObjectId::hex).collect(),
            description: md.description.clone(),
            user: md.username.clone(),
            hostname: md.hostname.clone(),
            workspace: md
                .workspace_name
                .as_deref()
                .map(|name| name.as_str().to_owned()),
            snapshot: md.is_snapshot,
            start: md.time.start.timestamp.0,
            end: md.time.end.timestamp.0,
        }
    }
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Version {
    details: Details,
    operation: Option<String>,
    predecessors: Vec<String>,
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum History {
    Log(usize),
    Delta(String),
    Evolution(String, usize),
    Workspaces,
}

async fn visible(repo: &ReadonlyRepo, change: &ChangeId) -> Result<Vec<String>> {
    let ids = repo.resolve_change_id(change).await?;
    let mut commits = ids
        .iter()
        .flat_map(|targets| targets.visible_with_offsets())
        .map(|(_, id)| id.hex())
        .collect::<Vec<_>>();
    commits.sort_unstable();
    Ok(commits)
}

// Compare even unrelated operation heads in a temporary index. Walking the
// two directional ranges skips common ancestors. Resolve all visible versions
// of each affected change on each side to preserve divergent siblings.
async fn delta(job: &Job, before: &Arc<ReadonlyRepo>, pin: &str) -> Result<Output> {
    use jj_lib::revset::ResolvedRevsetExpression as Expr;
    let loader = before.loader();
    let after = loader
        .load_at(&loader.load_operation(&workspace::op_id(pin)?).await?)
        .await?;
    let mut tx = before.start_transaction();
    tx.repo_mut().merge_index(&after)?;
    let left = Expr::commits(before.view().heads().iter().cloned().collect());
    let right = Expr::commits(after.view().heads().iter().cloned().collect());
    let difference = left
        .range(&right)
        .union(&right.range(&left))
        .evaluate(tx.repo())?;
    let mut ids = difference.stream();
    let mut changed = std::collections::BTreeSet::new();
    while let Some(id) = ids.next().await {
        job.check()?;
        let commit = before.store().get_commit_async(&id?).await?;
        changed.insert(commit.change_id().clone());
        ensure!(
            changed.len() <= job.options.max_records,
            Reject(atoms::output_limit())
        );
    }
    let mut rows = vec![];
    let mut budget = job.budget();
    for change in changed {
        job.check()?;
        let row = (
            change.reverse_hex(),
            visible(before, &change).await?,
            visible(&after, &change).await?,
        );
        ensure!(
            row.1.len().max(row.2.len()) <= job.options.max_records,
            Reject(atoms::output_limit())
        );
        budget.record(&row)?;
        rows.push(row);
    }
    Ok(Output::ChangeDelta(rows))
}

pub async fn read(job: &Job, repo: &Arc<ReadonlyRepo>, request: History) -> Result<Output> {
    let mut budget = job.budget();
    match request {
        History::Delta(to) => delta(job, repo, &to).await,
        History::Log(n) => {
            let stream = op_walk::walk_ancestors(slice::from_ref(repo.operation()));
            pin_mut!(stream);
            let mut rows = Vec::new();
            while let Some(result) = stream.next().await {
                job.check()?;
                if rows.len() == n {
                    return Ok(Output::Log((rows, true)));
                }
                let row = Record::from(&result?);
                budget.record(&row)?;
                rows.push(row);
            }
            Ok(Output::Log((rows, false)))
        }
        History::Evolution(raw, n) => {
            let stream = evolution::walk_predecessors(repo, &[query::commit_id(&raw)?]);
            pin_mut!(stream);
            let mut rows = Vec::new();
            while let Some(result) = stream.next().await {
                job.check()?;
                if rows.len() == n {
                    return Ok(Output::Versions((rows, true)));
                }
                let entry = result?;
                let row = Version {
                    details: Details::from(&entry.commit),
                    operation: entry.operation.as_ref().map(|op| op.id().hex()),
                    predecessors: entry.predecessor_ids().iter().map(ObjectId::hex).collect(),
                };
                budget.record(&row)?;
                rows.push(row);
            }
            Ok(Output::Versions((rows, false)))
        }
        History::Workspaces => {
            let mut rows = vec![];
            for (name, id) in repo.view().wc_commit_ids() {
                job.check()?;
                ensure!(
                    rows.len() < job.options.max_records,
                    Reject(atoms::output_limit())
                );
                budget.charge(name.as_str().len() + 40)?;
                rows.push((name.as_str().to_owned(), id.hex()));
            }
            Ok(Output::WorkingCopies(rows))
        }
    }
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum HistoryEdit {
    Undo,
    Restore(String),
    Revert(String),
}

async fn parent(op: &Operation) -> Result<Operation> {
    let mut parents = op.parents().await?;
    ensure!(parents.len() == 1, Reject(atoms::ambiguous_operation()));
    Ok(parents.remove(0))
}

pub async fn restore(tx: &mut Transaction, request: HistoryEdit) -> Result<&'static str> {
    let current = tx.base_repo().clone();
    let loader = current.loader();
    let undo_key = "jj.elixir.restored";
    let (target, desc) = match request {
        HistoryEdit::Undo => {
            let previous = match current.operation().metadata().attributes.get(undo_key) {
                Some(id) => loader.load_operation(&workspace::op_id(id)?).await?,
                None => current.operation().clone(),
            };
            let target = parent(&previous).await?;
            tx.set_attribute(undo_key.to_owned(), target.id().hex());
            (target, "undo operation")
        }
        HistoryEdit::Restore(ref raw) => (
            loader.load_operation(&workspace::op_id(raw)?).await?,
            "restore operation",
        ),
        HistoryEdit::Revert(ref raw) => (
            loader.load_operation(&workspace::op_id(raw)?).await?,
            "revert operation",
        ),
    };
    let at = loader.load_at(&target).await?;
    let mut view = if matches!(request, HistoryEdit::Revert(_)) {
        let old = loader.load_at(&parent(&target).await?).await?;
        tx.repo_mut().merge(&at, &old).await?;
        tx.repo().view().store_view().clone()
    } else {
        tx.repo_mut().merge_index(&at)?;
        at.view().store_view().clone()
    };
    // Never erase a workspace's registration as a side effect of chasing
    // history. Named workspace lifecycle is an explicit operation.
    ensure!(
        view.wc_commit_ids
            .keys()
            .eq(current.view().wc_commit_ids().keys()),
        Reject(atoms::unsupported_capability())
    );
    // Keep the restored tracking refs and their Git import baseline
    // together. Retaining only the latest baseline would make the next
    // import skip refs that an undo or restore removed from the mirror.
    // Actual Git refs and the checkout are never written here.
    view.git_heads
        .clone_from(&current.view().store_view().git_heads);
    tx.repo_mut().set_view(view);
    Ok(desc)
}

pub async fn reconcile(job: &mut Job, raw: Vec<String>) -> Result<Output> {
    let ws = workspace::open(&job.options)?;
    let loader = ws.repo_loader();
    let heads = loader.op_heads_store();
    let mut expected = raw
        .iter()
        .map(|s| workspace::op_id(s))
        .collect::<Result<Vec<_>>>()?;
    expected.sort();
    expected.dedup();
    ensure!(
        expected.len() > 1 && expected.len() == raw.len(),
        Reject(atoms::invalid_selector())
    );
    let mut ops = vec![];
    for id in &expected {
        job.check()?;
        ops.push(loader.load_operation(id).await?);
    }
    let (merged, _) = loader
        .merge_operations(
            ops,
            Some(ws.workspace_name()),
            Some("reconcile operations"),
            [],
        )
        .await?;
    let _lock = write::publication_lock(job, ws.repo_path())?;
    let mut seen = heads.get_op_heads().await?;
    seen.sort();
    job.failure.phase = atoms::before();
    ensure!(seen == expected, Reject(atoms::stale_operation()));
    job.check()?;
    job.failure.phase = atoms::execute();
    job.failure.outcome = atoms::unknown();
    heads.update_op_heads(&expected, merged.op_id()).await?;
    job.failure.phase = atoms::after();
    job.failure.outcome = atoms::applied();
    job.failure.operation_id = Some(merged.op_id().hex());
    Ok(Output::Written(merged.op_id().hex()))
}
