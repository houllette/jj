use std::fs;
use std::path::Path;
use std::sync::LazyLock;

use anyhow::{Context, Result, ensure};
use jj_frontend::workspace_env::{WorkspaceEnvironment, WorkspaceEnvironmentDiagnostics};
use jj_lib::config::{ConfigLayer, ConfigNamePathBuf, ConfigSource, StackedConfig};
use jj_lib::default_backend_factories::{
    default_backend_factories, default_working_copy_factories, default_workspace_loader_factory,
};
use jj_lib::fileset::FilesetAliasesMap;
use jj_lib::git::{self, GitImportOptions};
use jj_lib::gitignore::GitIgnoreFile;
use jj_lib::matchers::{EverythingMatcher, NothingMatcher};
use jj_lib::object_id::ObjectId;
use jj_lib::op_store::OperationId;
use jj_lib::operation::Operation;
use jj_lib::ref_name::WorkspaceName;
use jj_lib::repo::{ReadonlyRepo, Repo, RepoLoader};
use jj_lib::repo_path::RepoPath;
use jj_lib::revset::RevsetAliasesMap;
use jj_lib::settings::UserSettings;
use jj_lib::working_copy::SnapshotOptions;
use jj_lib::workspace::Workspace;
use std::sync::Arc;

use crate::job::{Job, Reject};
use crate::protocol::{Mode, Options, Output, atoms};

// Match the isolated CLI environment. Never load ambient user configuration,
// change process environment variables, or interpolate user data into TOML.
static DEFAULTS: LazyLock<StackedConfig> = LazyLock::new(|| {
    let mut defaults = StackedConfig::with_defaults();
    defaults.add_layer(
        ConfigLayer::parse(ConfigSource::Default, include_str!("revsets.toml"))
            .expect("bundled Jujutsu revset defaults"),
    );
    defaults
});

fn settings(options: &Options) -> Result<UserSettings> {
    let mut config = DEFAULTS.clone();
    let mut layer = ConfigLayer::empty(ConfigSource::CommandArg);
    for (key, value) in [
        ("user.name", options.author.0.as_str()),
        ("user.email", options.author.1.as_str()),
        ("operation.username", "jj"),
        ("operation.hostname", "local"),
        ("signing.behavior", "drop"),
        ("signing.backend", "none"),
        ("git.executable-path", "/dev/null/git"),
    ] {
        layer.set_value(key, value)?;
    }
    if let Some(extra) = &options.immutable_heads {
        layer.set_value(
            ConfigNamePathBuf::from_iter(["revset-aliases", "immutable_heads()"]),
            format!("builtin_immutable_heads() | ({extra})"),
        )?;
    }
    config.add_layer(layer);
    Ok(UserSettings::from_config_and_home_dir(config, None)?)
}

pub fn environment(workspace: &Workspace) -> Result<WorkspaceEnvironment> {
    let mut aliases = RevsetAliasesMap::new();
    let settings = workspace.settings();
    for name in settings.table_keys("revset-aliases") {
        let path = ConfigNamePathBuf::from_iter(["revset-aliases", name]);
        aliases.insert(name, settings.get_string(path)?, None)?;
    }
    Ok(WorkspaceEnvironment::new(
        &mut WorkspaceEnvironmentDiagnostics::new(),
        workspace,
        workspace.workspace_root(),
        Default::default(),
        FilesetAliasesMap::new(),
        aliases,
    )?)
}

pub fn open(options: &Options) -> Result<Workspace> {
    let root = Path::new(&options.root);
    Ok(default_workspace_loader_factory().create(root)?.load(
        &settings(options)?,
        &default_backend_factories(),
        &default_working_copy_factories(),
    )?)
}

pub fn locate(job: &Job) -> Result<Output> {
    let workspace = open(&job.options)?;
    let git = git::get_git_backend(workspace.repo_loader().store())?;
    let path = |p: &Path| {
        p.to_str()
            .map(str::to_owned)
            .ok_or(Reject(atoms::unsupported_path_encoding()))
    };
    let root = path(workspace.workspace_root())?;
    let git_dir = path(git.git_repo_path())?;
    job.budget().charge(root.len().max(git_dir.len()) + 1)?;
    Ok(Output::Paths((root, git_dir)))
}

pub fn op_id(raw: &str) -> Result<OperationId> {
    OperationId::try_from_hex(raw)
        .filter(|id| raw.len() == 128 && id.hex() == raw)
        .context("invalid operation ID")
}

pub async fn head(job: &mut Job, loader: &RepoLoader) -> Result<OperationId> {
    // load_at_head can reconcile divergent operations. Reads must never do so.
    let mut ids = loader
        .op_heads_store()
        .get_op_heads()
        .await
        .context(Reject(atoms::decode_failed()))?;
    ensure!(
        ids.iter().all(|id| id.as_bytes().len() == 64),
        Reject(atoms::decode_failed())
    );
    match ids.len() {
        1 => Ok(ids.remove(0)),
        0 => Err(Reject(atoms::decode_failed()).into()),
        _ => {
            job.failure.phase = atoms::before();
            job.budget().charge(ids.len() * 128)?;
            job.failure.heads = ids.iter().map(ObjectId::hex).collect();
            Err(Reject(atoms::divergent_operations()).into())
        }
    }
}

pub async fn operation(job: &mut Job, loader: &RepoLoader, pin: Option<&str>) -> Result<Operation> {
    let id = match pin {
        Some(raw) => op_id(raw)?,
        None => head(job, loader).await?,
    };
    Ok(loader.load_operation(&id).await?)
}

pub fn import_options(initial: bool) -> GitImportOptions {
    GitImportOptions {
        abandon_unreachable_commits: !initial,
        record_synthetic_predecessors: !initial,
        remote_auto_track_bookmarks: Default::default(),
    }
}

pub async fn init(job: &mut Job, mode: Mode, target: &Path) -> Result<Output> {
    let root = Path::new(&job.options.root);
    let settings = settings(&job.options)?;
    let name = WorkspaceName::DEFAULT;
    let sha1 = gix::hash::Kind::Sha1;
    job.check()?;
    job.failure.outcome = atoms::unknown();
    fs::create_dir_all(root)?;
    let (mut ws, repo) = match mode {
        Mode::Internal => Workspace::init_internal_git(&settings, root, name, sha1).await?,
        Mode::Colocated => Workspace::init_colocated_git(&settings, root, name, sha1).await?,
        Mode::External | Mode::Adopt => {
            Workspace::init_external_git(&settings, root, name, target).await?
        }
    };
    job.failure.outcome = atoms::applied();
    job.failure.phase = atoms::after();
    if matches!(mode, Mode::Colocated | Mode::Adopt) {
        fs::write(root.join(".jj/.gitignore"), "/*\n")?;
    }
    if matches!(mode, Mode::External | Mode::Adopt) {
        let mut tx = repo.start_transaction();
        tx.set_workspace_name(name);
        let stats = git::import_refs(tx.repo_mut(), &import_options(true)).await?;
        ensure!(
            stats.failed_ref_names.is_empty(),
            "incomplete initial Git import"
        );
        let head = git::import_head_commit(tx.repo_mut()).await?;
        let checkout = if let Some(head) = head {
            if matches!(mode, Mode::Adopt) {
                git::import_head(tx.repo_mut(), name, root).await?;
            }
            Some(tx.repo_mut().check_out(name.to_owned(), &head).await?)
        } else {
            None
        };
        let mut repo = repo;
        if tx.repo().has_changes() {
            tx.repo_mut().rebase_descendants().await?;
            job.check()?;
            repo = tx.commit("import git refs").await?;
            if let Some(commit) = checkout {
                if matches!(mode, Mode::Adopt) {
                    // Record HEAD as the parent without writing a single
                    // tracked file or staging existing edits.
                    let mut lock = ws.start_working_copy_mutation().await?;
                    lock.locked_wc().reset(&commit).await?;
                    lock.finish(repo.op_id().clone()).await?;
                } else {
                    ws.check_out(repo.op_id().clone(), None, &commit).await?;
                }
            }
        }
        if matches!(mode, Mode::Adopt) {
            snapshot_adoption(job, &mut ws, &repo).await?;
        }
    }
    Ok(Output::Flag(true))
}

/// jj git init tracks eligible files up to 1 MiB by default. Keep host
/// excludes isolated, while respecting the repository's own ignore files.
pub fn snapshot_options(repo: &ReadonlyRepo) -> Result<SnapshotOptions<'static>> {
    let backend = git::get_git_backend(repo.store())?;
    let mut ignores = GitIgnoreFile::empty();
    let git = backend.git_repo();
    if let Some(path) = git.config_snapshot().string("core.excludesFile") {
        let path = Path::new(std::str::from_utf8(&path)?);
        if path.is_absolute() {
            ignores = ignores.chain_with_file(RepoPath::root(), path.to_path_buf())?;
        }
    }
    ignores = ignores.chain_with_file(
        RepoPath::root(),
        backend.git_repo_path().join("info/exclude"),
    )?;
    Ok(SnapshotOptions {
        base_ignores: ignores,
        progress: None,
        start_tracking_matcher: &EverythingMatcher,
        force_tracking_matcher: &NothingMatcher,
        max_new_file_size: 1 << 20,
    })
}

async fn snapshot_adoption(job: &Job, ws: &mut Workspace, repo: &Arc<ReadonlyRepo>) -> Result<()> {
    job.check()?;
    let name = ws.workspace_name().to_owned();
    let root = ws.workspace_root().to_owned();
    let old_id = repo.view().get_wc_commit_id(&name).context("no checkout")?;
    let old = repo.store().get_commit_async(old_id).await?;
    let mut locked = ws.start_working_copy_mutation().await?;
    let (tree, _) = locked
        .locked_wc()
        .snapshot(&snapshot_options(repo)?)
        .await?;
    let mut op = repo.op_id().clone();
    if tree.tree_ids_and_labels() != old.tree().tree_ids_and_labels() {
        let mut tx = repo.start_transaction();
        tx.set_workspace_name(&name);
        tx.set_is_snapshot(true);
        let new = tx
            .repo_mut()
            .rewrite_commit(&old)
            .await
            .set_tree(tree)
            .write()
            .await?;
        tx.repo_mut()
            .set_wc_commit(name.clone(), new.id().clone())?;
        tx.repo_mut().rebase_descendants().await?;
        job.check()?;
        git::reset_head(tx.repo_mut(), &name, &root, (Some(&old), &new)).await?;
        op = tx.commit("snapshot working copy").await?.op_id().clone();
    }
    locked.finish(op).await?;
    Ok(())
}
