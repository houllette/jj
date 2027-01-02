use anyhow::{Result, ensure};
use jj_lib::object_id::ObjectId;
use jj_lib::op_store::{LocalRemoteRefTarget, RefTarget};
use jj_lib::operation::Operation;
use jj_lib::ref_name::RefName;
use jj_lib::repo::Repo;

use crate::job::{Job, Reject};
use crate::protocol::{Op, Output, Reference, atoms};

pub fn record(job: &Job, op: &Operation) -> Result<Output> {
    let metadata = op.metadata();
    let user = format!("{}@{}", metadata.username, metadata.hostname);
    let row = Op {
        id: op.id().hex(),
        parents: op.parent_ids().iter().map(ObjectId::hex).collect(),
        user,
    };
    job.budget().record(&row)?;
    Ok(Output::Operation(vec![row]))
}

pub async fn list(job: &Job, op: &Operation, tags: bool) -> Result<Output> {
    let view = op.view().await?;
    if tags {
        targets(job, view.tags())
    } else {
        targets(job, view.bookmarks())
    }
}

fn targets<'a>(
    job: &Job,
    groups: impl Iterator<Item = (&'a RefName, LocalRemoteRefTarget<'a>)>,
) -> Result<Output> {
    let mut rows = Vec::new();
    let mut budget = job.budget();
    for (name, group) in groups {
        job.check()?;
        let name = name.as_str();
        let mut push = |remote: Option<&str>, tracked: bool, target: &RefTarget| -> Result<()> {
            ensure!(
                rows.len() < job.options.max_records,
                Reject(atoms::output_limit())
            );
            let row = Reference {
                name: name.to_owned(),
                remote: remote.map(str::to_owned),
                tracked,
                present: target.is_present(),
                conflict: !target.is_resolved(),
                targets: target
                    .adds()
                    .map(|id| id.as_ref().map(ObjectId::hex).unwrap_or_default())
                    .collect(),
                removed: target
                    .removes()
                    .map(|id| id.as_ref().map(ObjectId::hex).unwrap_or_default())
                    .collect(),
            };
            budget.record(&row)?;
            rows.push(row);
            Ok(())
        };
        if group.local_target.is_present() || group.remote_refs.iter().any(|(_, r)| r.is_tracked())
        {
            push(None, false, group.local_target)?;
        }
        for tracked in [true, false] {
            for (remote, r) in &group.remote_refs {
                if tracked == r.is_tracked() {
                    push(Some(remote.as_str()), tracked, &r.target)?;
                }
            }
        }
    }
    Ok(Output::References(rows))
}

#[derive(rustler::NifTaggedEnum)]
#[rustler(decode)]
pub enum Edit {
    Set(Option<String>),
    Rename(String),
    Track(String, bool),
}

pub async fn edit(
    repo: &mut jj_lib::repo::MutableRepo,
    tag: bool,
    raw_name: &str,
    edit: Edit,
) -> Result<()> {
    use jj_lib::ref_name::RemoteName;
    let name = RefName::new(raw_name);
    let target = match edit {
        Edit::Set(id) => id
            .as_deref()
            .map(crate::query::commit_id)
            .transpose()?
            .map(RefTarget::normal)
            .unwrap_or_else(RefTarget::absent),
        Edit::Rename(destination) => {
            let dest = RefName::new(&destination);
            if tag {
                repo.set_local_tag_target(dest, repo.get_local_tag(name).clone());
            } else {
                repo.set_local_bookmark_target(dest, repo.get_local_bookmark(name).clone());
            }
            RefTarget::absent()
        }
        Edit::Track(remote, enabled) => {
            let symbol = name.to_remote_symbol(RemoteName::new(&remote));
            match (tag, enabled) {
                (true, true) => repo.track_remote_tag(symbol).await?,
                (true, false) => repo.untrack_remote_tag(symbol),
                (false, true) => repo.track_remote_bookmark(symbol).await?,
                (false, false) => repo.untrack_remote_bookmark(symbol),
            }
            return Ok(());
        }
    };
    if tag {
        repo.set_local_tag_target(name, target);
    } else {
        repo.set_local_bookmark_target(name, target);
    }
    Ok(())
}

// Transport is opt-in and runs outside the VM. Import exactly the requested
// remote-tracking branches. Remote tags live in jj's private namespace so a
// fetch cannot overwrite a Git tag with the same name.
pub async fn fetched(
    job: &Job,
    repo: &mut jj_lib::repo::MutableRepo,
    remote: &str,
    names: &[String],
    tags: &[String],
    track: bool,
) -> Result<()> {
    use jj_lib::git::{self, GitRefKind};
    use jj_lib::op_store::{RemoteRef, RemoteRefState};
    use jj_lib::ref_name::RemoteName;
    let remote = RemoteName::new(remote);
    let branches: std::collections::HashSet<&str> = names.iter().map(String::as_str).collect();
    let stats = git::import_some_refs(repo, &crate::workspace::import_options(false), |kind, s| {
        kind == GitRefKind::Bookmark && s.remote == remote && branches.contains(s.name.as_str())
    })
    .await?;
    ensure!(
        stats.failed_ref_names.is_empty(),
        "incomplete remote import"
    );
    for name in names {
        job.check()?;
        let symbol = RefName::new(name).to_remote_symbol(remote);
        let branch = repo.get_remote_bookmark(symbol);
        ensure!(branch.target.as_normal().is_some(), "missing remote branch");
        if track && !branch.is_tracked() {
            repo.track_remote_bookmark(symbol).await?;
        }
    }
    let git_repo = git::get_git_repo(repo.store())?;
    for name in tags {
        job.check()?;
        let key = format!("refs/jj/remote-tags/{}/{name}", remote.as_str());
        let mut reference = git_repo.find_reference(key.as_str())?;
        let raw = reference.peel_to_commit()?.id().to_string();
        let id = crate::query::commit_id(&raw)?;
        git::get_git_backend(repo.store())?.import_head_commits([&id])?;
        let commit = repo.store().get_commit_async(&id).await?;
        repo.add_heads(&[commit]).await?;
        let symbol = RefName::new(name).to_remote_symbol(remote);
        let old = repo.get_remote_tag(symbol).clone();
        let target = RefTarget::normal(id);
        let state = if track || old.is_tracked() {
            repo.merge_local_tag(symbol.name, old.tracked_target(), &target)
                .await?;
            RemoteRefState::Tracked
        } else {
            RemoteRefState::New
        };
        repo.set_remote_tag(symbol, RemoteRef { target, state });
    }
    Ok(())
}
