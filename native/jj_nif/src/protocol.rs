//! The finite set of BEAM terms accepted and produced by this adapter.
//! Repository data is always a binary. Only protocol tags become atoms.
use rustler::{Atom, NifMap, NifTaggedEnum, NifUnitEnum, NifUntaggedEnum};

pub mod atoms {
    rustler::atoms! {
        before, execute, after, decode,
        unchanged, unknown, applied,
        cancelled, timeout, output_limit, command_failed, transport_lost,
        unsupported_capability, unsupported_path_encoding, not_repository,
        stale_operation, divergent_operations, decode_failed, export_incomplete,
        file, symlink, submodule, directory, invalid_path, invalid_selector, invalid_fileset, invalid_revset,
        not_conflicted, immutable_revision, ambiguous_revision, not_fast_forward,
        ambiguous_operation, missing_path, conflicted_path, not_file,
        missing_revision, modified, rename, copy, context, added, removed,
        empty_selection,
        dirty_workspace,stale_workspace,unsafe_destination,missing_workspace,checkout_incomplete,
        chunk, done,
    }
}

#[derive(NifMap)]
#[rustler(decode)]
pub struct Options {
    pub root: String,
    pub git_dir: Option<String>,
    pub author: (String, String),
    pub immutable_heads: Option<String>,
    pub timeout: u64,
    pub max_output: usize,
    pub max_records: usize,
    pub max_diagnostics: usize,
}

#[derive(NifUnitEnum)]
pub enum Mode {
    Internal,
    External,
    Colocated,
    Adopt,
}

#[derive(NifUnitEnum)]
pub enum Selection {
    Exact,
    Root,
}

#[derive(NifTaggedEnum)]
pub enum Query {
    All,
    Root,
    ExportAncestry,
    RebaseScope(Vec<String>, String),
    RebaseDelta(String, Vec<String>),
    ImportTargets,
    Commit(String),
    Change(String),
    Bookmark(String),
    Range(String, String),
    Ancestors(String),
    Descendants(String),
    Expression(String),
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Write {
    History(crate::history::HistoryEdit),
    Transform(String, crate::transform::Transform),
    Batch(Vec<crate::action::Step>),
    BookmarkSet(String, String),
    ImportRefs,
    Fetched(String, Vec<String>, Vec<String>, bool),
    ExportRefs,
    ExportSelected(Vec<String>, Vec<String>),
    Reference(bool, String, crate::refs::Edit),
    Rebase(Selection, Vec<String>, String),
}

#[derive(NifTaggedEnum)]
#[rustler(decode)]
pub enum Request {
    Working(String, crate::working::Work),
    Reconcile(Vec<String>),
    History(String, crate::history::History),
    Validate(String, bool, String),
    Read(String, crate::content::Read),
    Init(Mode, String),
    Locate,
    GitInfo,
    CheckPaths(Vec<String>),
    GitRefs,
    Operation(Option<String>),
    Revisions(String, Query, usize, usize),
    Bookmarks(String),
    Tags(String),
    Diff(String, String, String),
    Compare(String, String, String, crate::patch::Comparison),
    Mutate(String, Write),
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Op {
    pub id: String,
    pub parents: Vec<String>,
    pub user: String,
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Reference {
    pub name: String,
    pub remote: Option<String>,
    pub tracked: bool,
    pub present: bool,
    pub conflict: bool,
    pub targets: Vec<String>,
    pub removed: Vec<String>,
}

#[derive(NifMap, serde::Serialize)]
#[rustler(encode)]
pub struct Revision {
    pub id: String,
    pub change: String,
    pub parents: Vec<String>,
    pub author: String,
    pub summary: String,
    pub bookmarks: Vec<String>,
    pub conflict: bool,
    pub paths: Vec<String>,
    pub empty: bool,
    pub hidden: bool,
    pub divergent: bool,
    pub immutable: bool,
}

pub type GitRef = (String, String, String, String);

#[derive(NifUntaggedEnum)]
#[rustler(encode)]
pub enum Output {
    Details(crate::content::Details),
    Warnings(Vec<String>),
    Entries(Vec<crate::content::Entry>),
    Flag(bool),
    Paths((String, String)),
    Operation(Vec<Op>),
    GitRefs(Vec<GitRef>),
    References(Vec<Reference>),
    Revisions(Vec<Revision>),
    Transaction((String, crate::action::Report)),
    Log((Vec<crate::history::Record>, bool)),
    ChangeDelta(Vec<(String, Vec<String>, Vec<String>)>),
    Versions((Vec<crate::history::Version>, bool)),
    WorkingCopies(Vec<(String, String)>),
    Status(crate::working::Status),
    Written(String),
    DiffEntries(Vec<crate::patch::Entry>),
    Bytes(usize),
}

#[derive(NifMap)]
#[rustler(encode)]
pub struct Failure {
    pub category: Atom,
    pub phase: Atom,
    pub outcome: Atom,
    pub diagnostics: String,
    pub heads: Vec<String>,
    pub operation_id: Option<String>,
}
