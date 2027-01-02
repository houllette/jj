//! Independent observation of Git. Never infer actual refs from jj tracking data.
use std::path::Path;

use anyhow::{Context, Result, ensure};
use bstr::{BStr, ByteSlice};
use gix::{ObjectId, Repository};

use crate::job::{Job, Reject};
use crate::protocol::{Output, atoms};

fn open(job: &Job) -> Result<Repository> {
    let dir = job
        .options
        .git_dir
        .as_deref()
        .context("missing Git directory")?;
    let options = gix::open::Options::isolated()
        .open_path_as_is(true)
        .strict_config(true);
    let git = gix::open_opts(Path::new(dir), options).context(Reject(atoms::not_repository()))?;
    ensure!(
        git.object_hash() == gix::hash::Kind::Sha1,
        Reject(atoms::unsupported_capability())
    );
    Ok(git)
}

pub fn info(job: &Job) -> Result<Output> {
    let git = open(job)?;
    git.head().context(Reject(atoms::not_repository()))?;
    Ok(Output::Flag(git.is_bare() && git.workdir().is_none()))
}

fn utf8(name: &BStr) -> Result<&str> {
    name.to_str()
        .context(Reject(atoms::unsupported_path_encoding()))
}

pub fn snapshot(job: &Job) -> Result<Output> {
    let git = open(job)?;
    let mut refs = Vec::new();
    let mut budget = job.budget();
    'refs: for item in git.references()?.all()? {
        job.check()?;
        let mut r = item?;
        let name = utf8(r.name().as_bstr())?;
        if name.starts_with("refs/jj/") || name == "refs/jj" {
            continue;
        }
        ensure!(name.starts_with("refs/"), Reject(atoms::decode_failed()));
        let name = name.to_owned();
        // Match for-each-ref: omit a dangling symref, report the terminal
        // name of a chain and never peel an annotated tag. Missing objects
        // and malformed references remain errors. Git counts the final
        // direct ref in its five levels, leaving four symbolic hops.
        let mut sym = String::new();
        for _ in 0..4 {
            let current = r.target();
            let Some(target) = current.try_name() else {
                break;
            };
            let Some(next) = git.try_find_reference(target)? else {
                continue 'refs;
            };
            sym = utf8(next.name().as_bstr())?.to_owned();
            r = next;
        }
        if r.target().try_name().is_some() {
            continue;
        }
        ensure!(
            refs.len() < job.options.max_records,
            Reject(atoms::output_limit())
        );
        let id = r.id();
        let kind = id.header()?.kind().to_string();
        budget.charge(name.len() + 40 + kind.len() + sym.len() + 4)?;
        refs.push((name, id.to_string(), kind, sym));
    }
    Ok(Output::GitRefs(refs))
}

pub fn check_paths(job: &mut Job, ids: &[String]) -> Result<Output> {
    job.failure.phase = atoms::before();
    let git = open(job)?;
    for raw in ids {
        let id = ObjectId::from_hex(raw.as_bytes())?;
        if id.is_null() {
            continue;
        }
        let mut budget = job.budget();
        let root = git.find_commit(id)?.tree_id()?.detach();
        let mut stack = vec![(root, 0usize)];
        while let Some((tree, prefix)) = stack.pop() {
            job.check()?;
            for entry in git.find_tree(tree)?.iter() {
                job.check()?;
                let entry = entry?;
                let len = prefix + utf8(entry.filename())?.len() + 1;
                if entry.mode().is_tree() {
                    stack.push((entry.object_id(), len));
                } else {
                    budget.charge(len)?;
                }
            }
        }
    }
    Ok(Output::Flag(true))
}
