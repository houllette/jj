//! Plain Git patch formatting for jj-lib's materialized diff. Adapted from
//! Jujutsu 0.48.0 cli/src/diff_util.rs, Apache-2.0, The Jujutsu Authors.
//! This renderer emits acknowledged binary chunks without terminal styling.
use std::ops::Range;

use crate::job::Reject;
use crate::protocol::atoms;
use anyhow::{Result, bail, ensure};
use bstr::BStr;
use futures::{StreamExt, TryStreamExt};
use jj_lib::conflicts::{ConflictMaterializeOptions, materialized_diff_stream};
use jj_lib::copies::{CopyOperation, CopyRecords};
use jj_lib::diff_presentation::LineCompareMode;
use jj_lib::diff_presentation::unified::{
    DiffLineType, GitDiffPart, git_diff_part, unified_diff_hunks,
};
use jj_lib::matchers::{EverythingMatcher, Matcher};
use jj_lib::merge::Diff;
use jj_lib::repo::Repo;
use rustler::{Atom, Binary, Encoder, Env, NewBinary, NifMap, Term};

use crate::job::{Budget, Job};
use crate::protocol::Output;
use crate::query::commit_id;
use crate::source_symbol::{SourceLanguage, SourceSymbolScanner};

const CHUNK: usize = 16 * 1024;

struct Patch<'a> {
    job: &'a Job,
    budget: Budget,
    buffer: Vec<u8>,
    bytes: usize,
}

impl Patch<'_> {
    fn push(&mut self, mut data: &[u8]) -> Result<()> {
        self.budget.charge(data.len())?;
        self.bytes += data.len();
        while !data.is_empty() {
            let n = (CHUNK - self.buffer.len()).min(data.len());
            self.buffer.extend_from_slice(&data[..n]);
            data = &data[n..];
            if self.buffer.len() == CHUNK {
                self.job.chunk(&self.buffer)?;
                self.buffer.clear();
            }
        }
        Ok(())
    }

    fn line(&mut self, text: &str) -> Result<()> {
        self.push(text.as_bytes())?;
        self.push(b"\n")
    }

    fn file(
        &mut self,
        from: &str,
        to: &str,
        copy: Option<CopyOperation>,
        left: GitDiffPart,
        right: GitDiffPart,
    ) -> Result<()> {
        self.line(&format!("diff --git a/{from} b/{to}"))?;
        let index = format!("index {}..{}", left.hash, right.hash);
        match (left.mode, right.mode) {
            (None, Some(mode)) => {
                self.line(&format!("new file mode {mode}"))?;
                self.line(&index)?;
            }
            (Some(mode), None) => {
                self.line(&format!("deleted file mode {mode}"))?;
                self.line(&index)?;
            }
            (Some(old), Some(new)) => {
                if let Some(op) = copy {
                    let kind = match op {
                        CopyOperation::Copy => "copy",
                        CopyOperation::Rename => "rename",
                    };
                    self.line(&format!("{kind} from {from}"))?;
                    self.line(&format!("{kind} to {to}"))?;
                }
                if old != new {
                    self.line(&format!("old mode {old}"))?;
                    self.line(&format!("new mode {new}"))?;
                    if left.hash != right.hash {
                        self.line(&index)?;
                    }
                } else if left.hash != right.hash {
                    self.line(&format!("{index} {old}"))?;
                }
            }
            (None, None) => bail!("missing both sides of patch"),
        }
        if left.content.contents == right.content.contents {
            return Ok(());
        }
        let old = if left.mode.is_some() {
            format!("a/{from}")
        } else {
            "/dev/null".into()
        };
        let new = if right.mode.is_some() {
            format!("b/{to}")
        } else {
            "/dev/null".into()
        };
        if left.content.is_binary || right.content.is_binary {
            return self.line(&format!("Binary files {old} and {new} differ"));
        }
        self.line(&format!("--- {old}"))?;
        self.line(&format!("+++ {new}"))?;
        let contents = Diff::new(
            BStr::new(&left.content.contents),
            BStr::new(&right.content.contents),
        );
        let language = to
            .rsplit('/')
            .next()
            .and_then(SourceLanguage::from_file_name)
            .unwrap_or(SourceLanguage::Generic);
        self.hunks(contents, language)
    }

    fn hunks(&mut self, contents: Diff<&BStr>, language: SourceLanguage) -> Result<()> {
        let before = SourceSymbolScanner::new(language, contents.before);
        let after = SourceSymbolScanner::new(language, contents.after);
        for hunk in unified_diff_hunks(contents, 3, LineCompareMode::Exact) {
            self.job.check()?;
            let left = &hunk.left_line_range;
            let right = &hunk.right_line_range;
            let header = format!(
                "@@ -{},{} +{},{} @@",
                line_number(left),
                left.len(),
                line_number(right),
                right.len()
            );
            self.push(header.as_bytes())?;
            let added = hunk
                .lines
                .iter()
                .any(|(kind, _)| *kind == DiffLineType::Added);
            let symbol = if added {
                after.find(right).or_else(|| before.find(left))
            } else {
                before.find(left).or_else(|| after.find(right))
            };
            if let Some(symbol) = symbol {
                self.push(b" ")?;
                self.push(trim_symbol(symbol))?;
            }
            self.push(b"\n")?;
            for (kind, tokens) in hunk.lines {
                self.push(match kind {
                    DiffLineType::Context => b" ",
                    DiffLineType::Removed => b"-",
                    DiffLineType::Added => b"+",
                })?;
                for (_, bytes) in &tokens {
                    self.push(bytes)?;
                }
                if tokens
                    .last()
                    .is_some_and(|(_, bytes)| !bytes.ends_with(b"\n"))
                {
                    self.push(b"\n\\ No newline at end of file\n")?;
                }
            }
        }
        Ok(())
    }
}

fn line_number(range: &Range<usize>) -> usize {
    range.start + usize::from(!range.is_empty())
}

fn trim_symbol(value: &[u8]) -> &[u8] {
    let mut end = value.len().min(80);
    if value.get(end).is_some_and(|b| !b.is_ascii()) {
        while end > 0 && !value[end - 1].is_ascii() {
            end -= 1;
        }
    }
    &value[..end]
}

#[derive(NifMap)]
#[rustler(decode)]
pub struct Comparison {
    pub fileset: String,
    pub interdiff: bool,
    pub structured: bool,
    pub context: usize,
}

struct Line(Vec<u8>);
impl Encoder for Line {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        let mut bytes = NewBinary::new(env, self.0.len());
        bytes.as_mut_slice().copy_from_slice(&self.0);
        Binary::from(bytes).to_term(env)
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct Hunk {
    old_start: usize,
    old_count: usize,
    new_start: usize,
    new_count: usize,
    lines: Vec<(Atom, Line)>,
}

#[derive(NifMap)]
#[rustler(encode)]
pub struct Entry {
    from: String,
    to: String,
    kind: Atom,
    old_mode: Option<String>,
    new_mode: Option<String>,
    binary: bool,
    hunks: Vec<Hunk>,
}

fn structured(
    job: &Job,
    budget: &mut Budget,
    file: (&str, &str, Option<CopyOperation>),
    left: GitDiffPart,
    right: GitDiffPart,
    context: usize,
) -> Result<Entry> {
    let (from, to, copy) = file;
    budget.charge(from.len() + to.len() + 32)?;
    let kind = match (left.mode, right.mode, copy) {
        (_, _, Some(CopyOperation::Rename)) => atoms::rename(),
        (_, _, Some(CopyOperation::Copy)) => atoms::copy(),
        (None, _, _) => atoms::added(),
        (_, None, _) => atoms::removed(),
        _ => atoms::modified(),
    };
    let binary = left.content.is_binary || right.content.is_binary;
    let mut hunks = vec![];
    if !binary && left.content.contents != right.content.contents {
        let diff = Diff::new(
            BStr::new(&left.content.contents),
            BStr::new(&right.content.contents),
        );
        for h in unified_diff_hunks(diff, context, LineCompareMode::Exact) {
            job.check()?;
            budget.charge(32)?;
            let mut lines = vec![];
            for (op, tokens) in h.lines {
                let kind = match op {
                    DiffLineType::Context => atoms::context(),
                    DiffLineType::Removed => atoms::removed(),
                    DiffLineType::Added => atoms::added(),
                };
                let mut bytes = vec![];
                budget.charge(8)?;
                for (_, token) in tokens {
                    budget.charge(token.len())?;
                    bytes.extend_from_slice(token);
                }
                lines.push((kind, Line(bytes)));
            }
            hunks.push(Hunk {
                old_start: line_number(&h.left_line_range),
                old_count: h.left_line_range.len(),
                new_start: line_number(&h.right_line_range),
                new_count: h.right_line_range.len(),
                lines,
            });
        }
    }
    Ok(Entry {
        from: from.to_owned(),
        to: to.to_owned(),
        kind,
        binary,
        hunks,
        old_mode: left.mode.map(str::to_owned),
        new_mode: right.mode.map(str::to_owned),
    })
}

pub async fn diff(job: &Job, repo: &dyn Repo, from: &str, to: &str) -> Result<Output> {
    compare(job, repo, from, to, &EverythingMatcher, None).await
}

pub async fn compare(
    job: &Job,
    repo: &dyn Repo,
    from: &str,
    to: &str,
    matcher: &dyn Matcher,
    opts: Option<&Comparison>,
) -> Result<Output> {
    let store = repo.store();
    let left = store.get_commit_async(&commit_id(from)?).await?;
    let right = store.get_commit_async(&commit_id(to)?).await?;
    let mut copies = CopyRecords::default();
    let before = if opts.is_some_and(|o| o.interdiff) {
        ensure!(
            repo.index().has_id(left.id()).await? && repo.index().has_id(right.id()).await?,
            Reject(atoms::missing_revision())
        );
        jj_lib::rewrite::rebase_to_dest_parent(repo.index(), std::slice::from_ref(&left), &right)
            .await?
    } else {
        copies.add_records(
            store
                .get_copy_records(None, left.id(), right.id())?
                .try_collect::<Vec<_>>()
                .await?,
        );
        left.tree()
    };
    let after = right.tree();
    let mut entries = vec![];
    let changes = before.diff_with_copies(&after, matcher, &copies);
    let labels = Diff::new(before.labels(), after.labels());
    let mut stream = materialized_diff_stream(store, changes, labels);
    let options = ConflictMaterializeOptions {
        marker_style: repo
            .base_repo()
            .settings()
            .get("ui.conflict-marker-style")?,
        marker_len: None,
        merge: store.merge_options().clone(),
    };
    let mut patch = Patch {
        job,
        budget: job.budget(),
        buffer: Vec::with_capacity(CHUNK),
        bytes: 0,
    };
    while let Some(entry) = stream.next().await {
        job.check()?;
        let path = entry.path;
        let values = entry.values?;
        let old = git_diff_part(path.source(), values.before, &options).await?;
        let new = git_diff_part(path.target(), values.after, &options).await?;
        if let Some(opts) = opts.filter(|o| o.structured) {
            ensure!(
                entries.len() < job.options.max_records,
                Reject(atoms::output_limit())
            );
            let file = (
                path.source().as_internal_file_string(),
                path.target().as_internal_file_string(),
                path.copy_operation(),
            );
            entries.push(structured(
                job,
                &mut patch.budget,
                file,
                old,
                new,
                opts.context,
            )?);
            continue;
        }
        patch.file(
            path.source().as_internal_file_string(),
            path.target().as_internal_file_string(),
            path.copy_operation(),
            old,
            new,
        )?;
    }
    if !patch.buffer.is_empty() {
        job.chunk(&patch.buffer)?;
    }
    if opts.is_some_and(|o| o.structured) {
        Ok(Output::DiffEntries(entries))
    } else {
        Ok(Output::Bytes(patch.bytes))
    }
}

#[cfg(test)]
mod tests {
    use super::{line_number, trim_symbol};

    #[test]
    fn empty_hunk_range_uses_preceding_line() {
        assert_eq!(line_number(&(0..0)), 0);
        assert_eq!(line_number(&(0..1)), 1);
        assert_eq!(line_number(&(6..6)), 6);
        assert_eq!(line_number(&(6..7)), 7);
    }

    #[test]
    fn hunk_context_limit_keeps_non_ascii_runs_whole() {
        let long = "x".repeat(82);
        assert_eq!(trim_symbol(long.as_bytes()), &long.as_bytes()[..80]);
        let prefix = "x".repeat(75);
        let split = format!("{prefix}雪山");
        assert_eq!(trim_symbol(split.as_bytes()), prefix.as_bytes());
        let fits = format!("{prefix}雪ab");
        assert_eq!(trim_symbol(fits.as_bytes()), fits.as_bytes());
    }
}
