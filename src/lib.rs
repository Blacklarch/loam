// SPDX-License-Identifier: GPL-3.0-only

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);

/// Android's trusted system certificates, newest store first. Android 14 and newer update the
/// Conscrypt APEX store; older releases only have the system image store.
pub const ANDROID_CERTIFICATE_STORES: [&str; 2] = [
    "/apex/com.android.conscrypt/cacerts",
    "/system/etc/security/cacerts",
];

const BUNDLE_NAME: &str = "ca-certificates.pem";
/// Records the tool directory the command links point into.
const TOOL_DIR_RECORD: &str = ".tool-dir";
const BEGIN_CERTIFICATE: &str = "-----BEGIN CERTIFICATE-----";
const END_CERTIFICATE: &str = "-----END CERTIFICATE-----";

/// Selects tools already installed in a trusted, executable directory.
/// On Android the app supplies its package-manager-provided native library directory.
///
/// A tool version is `libloam_NAME_VERSION.so`, which provides the command NAME. It may also
/// ship extra commands as `libloam_NAME_VERSION_COMMAND.so`, such as Git's `git-remote-https`.
/// Activation links every command of the selected version into [`ToolStore::bin_dir`], so tools
/// that start each other by name find the matching version on `PATH`.
///
/// Android installs an app at a new path on every update, so the tool directory moves. Call
/// [`ToolStore::refresh`] when the app starts; `activate` and the CLI's `run` also refresh when
/// they find the directory has moved.
pub struct ToolStore {
    tool_dir: PathBuf,
    state_dir: PathBuf,
}

impl ToolStore {
    pub fn new(tool_dir: impl AsRef<Path>, state_dir: impl Into<PathBuf>) -> io::Result<Self> {
        let tool_dir = tool_dir.as_ref().canonicalize()?;
        if !tool_dir.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "tool directory must be a directory",
            ));
        }
        Ok(Self {
            tool_dir,
            state_dir: state_dir.into(),
        })
    }

    /// The directory of command links for the active versions. Put it first on `PATH`.
    pub fn bin_dir(&self) -> PathBuf {
        self.state_dir.join("bin")
    }

    /// Publishes a new selection after checking that the complete tool already exists.
    pub fn activate(&self, name: &str, version: &str) -> io::Result<()> {
        let commands = self.commands(name, version)?;
        let _lock = self.lock()?;
        if self.needs_refresh() {
            self.refresh_locked()?;
        }
        let previous = self.selected_version(name).ok();

        for (command, path) in &commands {
            self.link(command, path)?;
        }
        let (staged, mut file) = self.stage(&self.state_dir)?;
        let result = (|| {
            writeln!(file, "{version}")?;
            file.sync_all()?;
            drop(file);
            fs::rename(&staged, self.selection_path(name))?;
            File::open(&self.state_dir)?.sync_all()
        })();
        if result.is_err() {
            let _ = fs::remove_file(&staged);
            return result;
        }

        // Remove commands that only the previous version provided.
        if let Some(previous) = previous.filter(|previous| previous != version) {
            for (command, path) in self.commands(name, &previous).unwrap_or_default() {
                let link = self.bin_dir().join(&command);
                if !commands.contains_key(&command) && fs::read_link(&link).ok() == Some(path) {
                    fs::remove_file(link)?;
                }
            }
        }
        File::open(self.bin_dir())?.sync_all()
    }

    /// Whether the command links were made for a different tool directory, or never recorded one.
    pub fn needs_refresh(&self) -> bool {
        fs::read(self.state_dir.join(TOOL_DIR_RECORD))
            .ok()
            .as_deref()
            != Some(self.tool_dir.as_os_str().as_encoded_bytes())
    }

    /// Relinks the commands of every active tool into the current tool directory. A tool whose
    /// selected version is no longer installed, such as one whose split was removed, is
    /// deactivated and its commands removed. Returns the names of the deactivated tools.
    pub fn refresh(&self) -> io::Result<Vec<String>> {
        let _lock = self.lock()?;
        self.refresh_locked()
    }

    fn refresh_locked(&self) -> io::Result<Vec<String>> {
        let mut deactivated = Vec::new();
        let mut linked = BTreeMap::new();
        for entry in fs::read_dir(&self.state_dir)? {
            let file_name = entry?.file_name();
            let Some(name) = file_name
                .to_str()
                .and_then(|file| file.strip_suffix(".active"))
            else {
                continue;
            };
            let version = self.selected_version(name)?;
            match self.commands(name, &version) {
                Ok(commands) => linked.extend(commands),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    fs::remove_file(self.selection_path(name))?;
                    deactivated.push(name.to_owned());
                }
                Err(error) => return Err(error),
            }
        }
        for (command, path) in &linked {
            self.link(command, path)?;
        }
        // Remove links that no active version provides. Loam owns this directory.
        for entry in fs::read_dir(self.bin_dir())? {
            let entry = entry?;
            let stale = entry.file_type()?.is_symlink()
                && entry
                    .file_name()
                    .to_str()
                    .is_none_or(|command| !linked.contains_key(command));
            if stale {
                fs::remove_file(entry.path())?;
            }
        }
        let (staged, mut file) = self.stage(&self.state_dir)?;
        let result = (|| {
            file.write_all(self.tool_dir.as_os_str().as_encoded_bytes())?;
            file.sync_all()?;
            drop(file);
            fs::rename(&staged, self.state_dir.join(TOOL_DIR_RECORD))
        })();
        if result.is_err() {
            let _ = fs::remove_file(&staged);
            return result.map(|()| deactivated);
        }
        File::open(self.bin_dir())?.sync_all()?;
        File::open(&self.state_dir)?.sync_all()?;
        deactivated.sort();
        Ok(deactivated)
    }

    /// One change to the links and selections at a time.
    fn lock(&self) -> io::Result<File> {
        fs::create_dir_all(self.bin_dir())?;
        let lock = File::create(self.state_dir.join(".lock"))?;
        lock.lock()?;
        Ok(lock)
    }

    /// Resolves the selected generation once, before launching a process.
    pub fn resolve(&self, name: &str) -> io::Result<PathBuf> {
        let version = self.selected_version(name)?;
        self.executable(name, &version)
    }

    /// Resolves a command of an active version: a tool name, or an extra command such as
    /// `ssh-keygen`. The command's link must point at an executable in the tool directory.
    pub fn resolve_command(&self, command: &str) -> io::Result<PathBuf> {
        validate_name(command)?;
        if self.selection_path(command).exists() {
            return self.resolve(command);
        }
        let target = fs::read_link(self.bin_dir().join(command))?;
        if target.parent() != Some(self.tool_dir.as_path()) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("{command} does not point into the tool directory"),
            ));
        }
        check_executable(&target)?;
        Ok(target)
    }

    /// Returns a PEM bundle of Android's trusted system certificates, rebuilding it when the
    /// store has changed. Returns `None` when no Android certificate store exists.
    pub fn certificate_bundle(&self) -> io::Result<Option<PathBuf>> {
        self.certificate_bundle_from(&ANDROID_CERTIFICATE_STORES)
    }

    /// Like [`ToolStore::certificate_bundle`], reading the first existing store in `stores`.
    pub fn certificate_bundle_from(
        &self,
        stores: &[impl AsRef<Path>],
    ) -> io::Result<Option<PathBuf>> {
        let Some(store) = stores
            .iter()
            .map(AsRef::as_ref)
            .find(|store| store.is_dir())
        else {
            return Ok(None);
        };
        let mut files = fs::read_dir(store)?
            .map(|entry| entry.map(|entry| entry.path()))
            .collect::<io::Result<Vec<_>>>()?;
        files.retain(|path| path.is_file());
        files.sort();
        let metadata = fs::metadata(store)?;
        // Identifies the store's contents, so an updated store replaces the bundle even when
        // its timestamps are older than the bundle.
        let header = format!(
            "# Generated by Loam from {} (modified {}.{}, {} files). Do not edit.\n",
            store.display(),
            metadata.mtime(),
            metadata.mtime_nsec(),
            files.len()
        );
        let bundle = self.state_dir.join(BUNDLE_NAME);
        if let Ok(existing) = fs::read_to_string(&bundle)
            && existing.starts_with(&header)
        {
            return Ok(Some(bundle));
        }

        let mut text = header;
        let mut count = 0;
        for path in &files {
            // Android's files hold one PEM certificate followed by a text dump; keep only PEM.
            let contents = fs::read_to_string(path)?;
            let mut rest = contents.as_str();
            while let Some(start) = rest.find(BEGIN_CERTIFICATE) {
                let Some(length) = rest[start..].find(END_CERTIFICATE) else {
                    break;
                };
                let end = start + length + END_CERTIFICATE.len();
                text.push_str(&rest[start..end]);
                text.push('\n');
                count += 1;
                rest = &rest[end..];
            }
        }
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("no certificates in {}", store.display()),
            ));
        }

        fs::create_dir_all(&self.state_dir)?;
        let (staged, mut file) = self.stage(&self.state_dir)?;
        let result = (|| {
            file.write_all(text.as_bytes())?;
            file.sync_all()?;
            drop(file);
            fs::rename(&staged, &bundle)
        })();
        if result.is_err() {
            let _ = fs::remove_file(&staged);
        }
        result.map(|()| Some(bundle))
    }

    fn selected_version(&self, name: &str) -> io::Result<String> {
        validate_name(name)?;
        let version = fs::read_to_string(self.selection_path(name))?;
        Ok(version.strip_suffix('\n').unwrap_or(&version).to_owned())
    }

    /// Every command a tool version provides, keyed by command name.
    fn commands(&self, name: &str, version: &str) -> io::Result<BTreeMap<String, PathBuf>> {
        let mut commands = BTreeMap::from([(name.to_owned(), self.executable(name, version)?)]);
        let prefix = format!("libloam_{name}_{version}_");
        for entry in fs::read_dir(&self.tool_dir)? {
            let file_name = entry?.file_name();
            let Some(command) = file_name
                .to_str()
                .and_then(|file| file.strip_prefix(&prefix))
                .and_then(|file| file.strip_suffix(".so"))
            else {
                continue;
            };
            validate_name(command)?;
            let path = self.tool_dir.join(&file_name);
            check_executable(&path)?;
            commands.insert(command.to_owned(), path);
        }
        Ok(commands)
    }

    fn executable(&self, name: &str, version: &str) -> io::Result<PathBuf> {
        validate_name(name)?;
        validate_version(version)?;
        let path = self.tool_dir.join(format!("libloam_{name}_{version}.so"));
        check_executable(&path)?;
        Ok(path)
    }

    /// Atomically points `bin/COMMAND` at `target`.
    fn link(&self, command: &str, target: &Path) -> io::Result<()> {
        loop {
            let staged = self.staged_path(&self.bin_dir());
            match symlink(target, &staged) {
                Ok(()) => {
                    let result = fs::rename(&staged, self.bin_dir().join(command));
                    if result.is_err() {
                        let _ = fs::remove_file(&staged);
                    }
                    return result;
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
    }

    fn selection_path(&self, name: &str) -> PathBuf {
        self.state_dir.join(format!("{name}.active"))
    }

    fn staged_path(&self, dir: &Path) -> PathBuf {
        let sequence = TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        dir.join(format!(".stage-{}-{sequence}", std::process::id()))
    }

    fn stage(&self, dir: &Path) -> io::Result<(PathBuf, File)> {
        loop {
            let path = self.staged_path(dir);
            match OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(file) => return Ok((path, file)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
    }
}

fn check_executable(path: &Path) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o111 == 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("{} is not an executable regular file", path.display()),
        ));
    }
    Ok(())
}

fn validate_name(name: &str) -> io::Result<()> {
    let valid = name.len() <= 64
        && name.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && name
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-');
    if valid {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid tool name",
        ))
    }
}

fn validate_version(version: &str) -> io::Result<()> {
    let valid = version.len() <= 32
        && version
            .split('.')
            .all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()));
    if valid {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid tool version",
        ))
    }
}
