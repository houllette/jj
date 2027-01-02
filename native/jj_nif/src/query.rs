use std::collections::HashMap;
use std::sync::Arc;

use anyhow::{Context, Result};
use futures::StreamExt;
use jj_frontend::workspace_env::WorkspaceEnvironment;
use jj_lib::backend::{ChangeId, CommitId};
use jj_lib::object_id::{HexPrefix, ObjectId};
use jj_lib::ref_name::RefName;
use jj_lib::repo::{ReadonlyRepo, Repo};
use jj_lib::revset::{self, RevsetDiagnostics, SymbolResolver, UserRevsetExpression as Expr};

use crate::job::Job;
use crate::protocol::{Output, Query, Revision};

pub fn commit_id(raw: &str) -> Result<CommitId> {
    CommitId::try_from_hex(raw)
        .filter(|id| raw.len() == 40 && id.hex() == raw)
        .context("invalid commit ID")
}

// Only the explicit expression API accepts syntax. In particular, a bookmark
// named "all()" or a full hash can only select that literal target.
async fn expression(
    repo: &ReadonlyRepo,
    env: &WorkspaceEnvironment,
    query: &Query,
) -> Result<Arc<Expr>> {
    let visible = || Expr::visible_heads().ancestors();
    let parse = |s| {
        revset::parse(
            &mut RevsetDiagnostics::new(),
            s,
            &env.revset_parse_context(),
        )
    };
    Ok(match query {
        Query::All => Expr::all(),
        Query::Root => Expr::root(),
        Query::ExportAncestry => parse("ancestors(bookmarks())")?,
        Query::ImportTargets => parse(
            r#"bookmarks() | remote_bookmarks(remote=glob:"*") | tags() | remote_tags(remote=glob:"*")"#,
        )?,
        Query::RebaseScope(sources, destination) => {
            let ids = sources
                .iter()
                .map(|s| commit_id(s))
                .collect::<Result<Vec<_>>>()?;
            Expr::commits(ids)
                .descendants()
                .union(&Expr::commit(commit_id(destination)?))
        }
        Query::RebaseDelta(previous, original) => {
            // A guarded write has one known parent. A range between the
            // before/after heads prunes their common history. Include retained
            // IDs for no-ops and any lost sibling so it cannot go unnoticed.
            let old = repo
                .loader()
                .load_operation(&crate::workspace::op_id(previous)?)
                .await?;
            let heads = Expr::commits(old.view().await?.heads().iter().cloned().collect());
            let next = Expr::visible_heads();
            let checked = Expr::commits(
                original
                    .iter()
                    .map(|s| commit_id(s))
                    .collect::<Result<Vec<_>>>()?,
            );
            let added = heads.range(&next);
            let lost = next.range(&heads).minus(&checked);
            let unchanged = checked.intersection(&next.ancestors());
            added.union(&lost).union(&unchanged)
        }
        Query::Commit(raw) => Expr::commit_id_prefix(HexPrefix::from_id(&commit_id(raw)?))
            .present()
            .intersection(&visible()),
        Query::Change(raw) => {
            let id = ChangeId::try_from_reverse_hex(raw)
                .filter(|id| raw.len() == 32 && id.reverse_hex() == *raw)
                .context("invalid change ID")?;
            Expr::change_id_prefix(HexPrefix::from_id(&id))
                .present()
                .intersection(&visible())
        }
        Query::Bookmark(name) => {
            let target = repo.view().get_local_bookmark(RefName::new(name));
            Expr::commits(target.present_adds().cloned().collect()).intersection(&visible())
        }
        Query::Range(start, end) => {
            Expr::commit(commit_id(start)?).dag_range_to(&Expr::commit(commit_id(end)?))
        }
        Query::Ancestors(id) => Expr::commit(commit_id(id)?).ancestors(),
        Query::Descendants(id) => Expr::commit(commit_id(id)?).descendants(),
        Query::Expression(text) => parse(text)?,
    })
}

pub async fn revisions(
    job: &Job,
    repo: &ReadonlyRepo,
    env: &WorkspaceEnvironment,
    query: &Query,
    limit: usize,
    offset: usize,
) -> Result<Output> {
    let expr = expression(repo, env, query).await?;
    let prefixes = env.new_id_prefix_context();
    let symbols = SymbolResolver::new(
        repo,
        env.revset_parse_context().extensions.symbol_resolvers(),
    )
    .with_id_prefix_context(&prefixes);
    let resolved = expr.resolve_user_expression(repo, &symbols).await?;
    let selected = resolved.evaluate()?;
    let immutable = env
        .resolve_immutable_expression(repo, false)
        .await?
        .evaluate(repo)?
        .containing_fn();
    let mut rows = Vec::new();
    let mut selected_rows = HashMap::new();
    let mut budget = job.budget();
    let mut stream = selected.stream();
    for _ in 0..offset {
        job.check()?;
        if stream.next().await.transpose()?.is_none() {
            break;
        }
    }
    let mut ids = stream.take(limit);
    while let Some(id) = ids.next().await {
        job.check()?;
        let commit = repo.store().get_commit_async(&id?).await?;
        let targets = repo.resolve_change_id(commit.change_id()).await?;
        let hidden = targets.as_ref().is_none_or(|t| !t.has_visible(commit.id()));
        let divergent = targets.as_ref().is_some_and(|t| t.is_divergent());
        let line = commit.description().lines().next().unwrap_or_default();
        let summary = &line[..line.floor_char_boundary(256)];
        let author = &commit.author().name;
        budget
            .charge(40 + 32 + 40 * commit.parent_ids().len() + author.len() + summary.len() + 5)?;
        let mut paths = Vec::new();
        if commit.has_conflict() {
            let mut conflicts = commit.tree().conflicts();
            while let Some((path, value)) = conflicts.next().await {
                job.check()?;
                value?;
                budget.charge(path.as_internal_file_string().len())?;
                paths.push(path.as_internal_file_string().to_owned());
            }
        }
        selected_rows.insert(commit.id().clone(), rows.len());
        rows.push(Revision {
            id: commit.id().hex(),
            change: commit.change_id().reverse_hex(),
            parents: commit.parent_ids().iter().map(ObjectId::hex).collect(),
            author: author.clone(),
            summary: summary.to_owned(),
            bookmarks: Vec::new(),
            conflict: commit.has_conflict(),
            paths,
            empty: commit.is_empty(repo.index()).await?,
            hidden,
            divergent,
            immutable: immutable(commit.id()).await?,
        });
    }
    // local_bookmarks_for_commit would rescan the whole ref table per row.
    // Index just this page, preserving jj's lexicographic bookmark order.
    if !rows.is_empty() {
        for (name, target) in repo.view().local_bookmarks() {
            job.check()?;
            for id in target.present_adds() {
                if let Some(&index) = selected_rows.get(id) {
                    let names = &mut rows[index].bookmarks;
                    if names.last().map(String::as_str) != Some(name.as_str()) {
                        budget.charge(name.as_str().len())?;
                        names.push(name.as_str().to_owned());
                    }
                }
            }
        }
    }
    let mut encoded = job.budget();
    for row in &rows {
        job.check()?;
        encoded.record(row)?;
    }
    Ok(Output::Revisions(rows))
}

// Parse in the same alias and path context as a real query. Resolve symbols
// at the requested operation but never materialize a page of revisions.
pub async fn validate(
    job: &mut Job,
    repo: &ReadonlyRepo,
    env: &WorkspaceEnvironment,
    fileset: bool,
    source: &str,
) -> Result<Output> {
    use crate::job::Reject;
    use crate::protocol::atoms;
    use jj_lib::fileset::{self, FilesetDiagnostics};
    job.failure.phase = atoms::before();
    let mut warnings = Vec::new();
    let mut bytes = 0;
    let mut budget = job.budget();
    let mut add = |message: String| -> Result<()> {
        job.check()?;
        bytes += message.len();
        anyhow::ensure!(
            bytes <= job.options.max_diagnostics && warnings.len() < job.options.max_records,
            Reject(atoms::output_limit())
        );
        budget.charge(message.len())?;
        warnings.push(message);
        Ok(())
    };
    if fileset {
        let mut diagnostics = FilesetDiagnostics::new();
        fileset::parse(&mut diagnostics, source, &env.fileset_parse_context())
            .context(Reject(atoms::invalid_fileset()))?;
        for warning in diagnostics.iter() {
            add(warning.to_string())?;
        }
    } else {
        let mut diagnostics = RevsetDiagnostics::new();
        let expression = revset::parse(&mut diagnostics, source, &env.revset_parse_context())
            .context(Reject(atoms::invalid_revset()))?;
        let prefixes = env.new_id_prefix_context();
        let symbols = SymbolResolver::new(
            repo,
            env.revset_parse_context().extensions.symbol_resolvers(),
        )
        .with_id_prefix_context(&prefixes);
        expression
            .resolve_user_expression(repo, &symbols)
            .await
            .context(Reject(atoms::invalid_revset()))?;
        for warning in diagnostics.iter() {
            add(warning.to_string())?;
        }
    }
    Ok(Output::Warnings(warnings))
}
