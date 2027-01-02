mod action;
mod content;
mod git;
mod history;
mod job;
mod patch;
mod protocol;
mod query;
mod refs;
#[rustfmt::skip]
#[path = "../vendor/source_symbol.rs"]
mod source_symbol;
mod transform;
mod working;
mod workspace;
mod write;

use std::path::Path;

use anyhow::Result;
use job::Job;
use protocol::{Output, Request};

async fn execute(job: &mut Job, request: Request) -> Result<Output> {
    match request {
        Request::Working(pin, work) => working::run(job, &pin, work).await,
        Request::Reconcile(ids) => history::reconcile(job, ids).await,
        Request::Validate(pin, fileset, source) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            query::validate(
                job,
                repo.as_ref(),
                &workspace::environment(&ws)?,
                fileset,
                &source,
            )
            .await
        }
        Request::History(pin, request) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            history::read(job, &repo, request).await
        }
        Request::Read(pin, request) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            content::read(job, &repo, &workspace::environment(&ws)?, request).await
        }
        Request::Init(mode, target) => workspace::init(job, mode, Path::new(&target)).await,
        Request::Locate => workspace::locate(job),
        Request::GitInfo => git::info(job),
        Request::GitRefs => git::snapshot(job),
        Request::CheckPaths(ids) => git::check_paths(job, &ids),
        Request::Operation(pin) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), pin.as_deref()).await?;
            refs::record(job, &op)
        }
        Request::Bookmarks(ref pin) | Request::Tags(ref pin) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(pin)).await?;
            refs::list(job, &op, matches!(request, Request::Tags(_))).await
        }
        Request::Revisions(pin, query, limit, offset) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            query::revisions(
                job,
                repo.as_ref(),
                &workspace::environment(&ws)?,
                &query,
                limit,
                offset,
            )
            .await
        }
        Request::Mutate(pin, request) => write::mutate(job, &pin, request).await,
        Request::Compare(pin, from, to, opts) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            let matcher = content::matcher(&workspace::environment(&ws)?, &opts.fileset)?;
            patch::compare(job, repo.as_ref(), &from, &to, &*matcher, Some(&opts)).await
        }
        Request::Diff(pin, from, to) => {
            let ws = workspace::open(&job.options)?;
            let op = workspace::operation(job, ws.repo_loader(), Some(&pin)).await?;
            let repo = ws.load_at(&op).await?;
            patch::diff(job, repo.as_ref(), &from, &to).await
        }
    }
}

rustler::init!("Elixir.JJ.Internal.Native.Nif");
