// SPDX-License-Identifier: GPL-3.0-only

use loam::ToolStore;
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::PathBuf;
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static FIXTURE_SEQUENCE: AtomicU64 = AtomicU64::new(0);

struct Fixture {
    root: PathBuf,
    tools: PathBuf,
    state: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let time = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        let sequence = FIXTURE_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "loam-{}-{}-{sequence}",
            std::process::id(),
            time.as_nanos(),
        ));
        let tools = root.join("tools");
        fs::create_dir(&root).unwrap();
        fs::create_dir(&tools).unwrap();
        let tools = tools.canonicalize().unwrap();
        let state = root.join("state");
        Self { root, tools, state }
    }

    fn add_tool(&self, version: &str) -> PathBuf {
        self.add_file(
            &format!("libloam_example_{version}.so"),
            "#!/bin/sh\nprintf '<%s>\\n' \"$@\"\nexit 7\n",
        )
    }

    fn add_file(&self, name: &str, script: &str) -> PathBuf {
        let path = self.tools.join(name);
        fs::write(&path, script).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        path
    }

    fn store(&self) -> ToolStore {
        ToolStore::new(&self.tools, &self.state).unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn activates_and_reopens_a_generation() {
    let fixture = Fixture::new();
    let store = fixture.store();
    let first = fixture.add_tool("1.0");
    let second = fixture.add_tool("2.0");
    store.activate("example", "1.0").unwrap();
    assert_eq!(fixture.store().resolve("example").unwrap(), first);
    store.activate("example", "2.0").unwrap();
    assert_eq!(store.resolve("example").unwrap(), second);
    assert!(first.exists());
}

#[test]
fn invalid_activation_leaves_the_previous_generation_selected() {
    let fixture = Fixture::new();
    let store = fixture.store();
    let previous = fixture.add_tool("1.0");
    store.activate("example", "1.0").unwrap();
    assert_eq!(
        store.activate("example", "9.9").unwrap_err().kind(),
        ErrorKind::NotFound
    );
    assert_eq!(
        store.activate("../example", "1.0").unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(
        store.activate("example", "../1").unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    symlink(&previous, fixture.tools.join("libloam_example_2.0.so")).unwrap();
    assert_eq!(
        store.activate("example", "2.0").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(store.resolve("example").unwrap(), previous);
}

#[test]
fn concurrent_activations_publish_a_complete_selection() {
    let fixture = Fixture::new();
    let store = Arc::new(fixture.store());
    let first = fixture.add_tool("1.0");
    let second = fixture.add_tool("2.0");
    std::thread::scope(|threads| {
        for version in ["1.0", "2.0"] {
            let store = Arc::clone(&store);
            threads.spawn(move || {
                for _ in 0..10 {
                    store.activate("example", version).unwrap();
                }
            });
        }
    });
    let selected = store.resolve("example").unwrap();
    assert!(selected == first || selected == second);
    assert_eq!(
        fs::read_link(store.bin_dir().join("example")).unwrap(),
        selected
    );
    // No staged files are left behind.
    for dir in [&fixture.state, &store.bin_dir()] {
        for entry in fs::read_dir(dir).unwrap() {
            let name = entry.unwrap().file_name();
            assert!(!name.to_string_lossy().starts_with(".stage-"), "{name:?}");
        }
    }
}

#[test]
fn cli_passes_arguments_and_the_tools_exit_status() {
    let fixture = Fixture::new();
    fixture.add_tool("1.0");
    fixture.store().activate("example", "1.0").unwrap();

    let result = Command::new(env!("CARGO_BIN_EXE_loam"))
        .arg(&fixture.tools)
        .arg(&fixture.state)
        .args(["run", "example", "two words", "literal; argument"])
        .output()
        .unwrap();
    assert_eq!(result.status.code(), Some(7));
    assert_eq!(result.stdout, b"<two words>\n<literal; argument>\n");
}

#[test]
fn activation_links_a_versions_commands_and_removes_stale_ones() {
    let fixture = Fixture::new();
    let store = fixture.store();
    let first = fixture.add_tool("1.0");
    let helper = fixture.add_file("libloam_example_1.0_example-helper.so", "#!/bin/sh\n");
    let shared = fixture.add_file("libloam_example_1.0_example-shared.so", "#!/bin/sh\n");
    let second = fixture.add_tool("2.0");
    let shared_two = fixture.add_file("libloam_example_2.0_example-shared.so", "#!/bin/sh\n");
    let other = fixture.add_file("libloam_other_1.0.so", "#!/bin/sh\n");
    let bin = store.bin_dir();

    store.activate("example", "1.0").unwrap();
    store.activate("other", "1.0").unwrap();
    assert_eq!(fs::read_link(bin.join("example")).unwrap(), first);
    assert_eq!(fs::read_link(bin.join("example-helper")).unwrap(), helper);
    assert_eq!(fs::read_link(bin.join("example-shared")).unwrap(), shared);

    store.activate("example", "2.0").unwrap();
    assert_eq!(fs::read_link(bin.join("example")).unwrap(), second);
    assert_eq!(
        fs::read_link(bin.join("example-shared")).unwrap(),
        shared_two
    );
    assert!(fs::symlink_metadata(bin.join("example-helper")).is_err());
    assert_eq!(fs::read_link(bin.join("other")).unwrap(), other);

    store.activate("example", "1.0").unwrap();
    assert_eq!(fs::read_link(bin.join("example-helper")).unwrap(), helper);
}

#[test]
fn activation_rejects_a_helper_that_is_not_executable() {
    let fixture = Fixture::new();
    let store = fixture.store();
    fixture.add_tool("1.0");
    let helper = fixture.add_file("libloam_example_1.0_example-helper.so", "#!/bin/sh\n");
    fs::set_permissions(&helper, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        store.activate("example", "1.0").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(store.resolve("example").is_err());
}

#[test]
fn cli_run_finds_helpers_on_path() {
    let fixture = Fixture::new();
    fixture.add_file(
        "libloam_example_1.0.so",
        "#!/bin/sh\nexec example-helper \"$@\"\n",
    );
    fixture.add_file(
        "libloam_example_1.0_example-helper.so",
        "#!/bin/sh\nprintf 'helper <%s>\\n' \"$@\"\n",
    );
    fixture.store().activate("example", "1.0").unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_loam"))
        .arg(&fixture.tools)
        .arg(&fixture.state)
        .args(["run", "example", "argument"])
        .env("PATH", "/usr/bin:/bin")
        .output()
        .unwrap();
    assert_eq!(result.stdout, b"helper <argument>\n", "{result:?}");
}

#[test]
fn run_accepts_a_linked_command_but_only_into_the_tool_directory() {
    let fixture = Fixture::new();
    fixture.add_file("libloam_example_1.0.so", "#!/bin/sh\n");
    fixture.add_file(
        "libloam_example_1.0_example-helper.so",
        "#!/bin/sh\nprintf 'helper <%s>\\n' \"$@\"\n",
    );
    let store = fixture.store();
    store.activate("example", "1.0").unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_loam"))
        .arg(&fixture.tools)
        .arg(&fixture.state)
        .args(["run", "example-helper", "argument"])
        .output()
        .unwrap();
    assert_eq!(result.stdout, b"helper <argument>\n", "{result:?}");

    let outside = fixture.root.join("outside.sh");
    fs::write(&outside, "#!/bin/sh\n").unwrap();
    fs::set_permissions(&outside, fs::Permissions::from_mode(0o700)).unwrap();
    std::os::unix::fs::symlink(&outside, fixture.state.join("bin/planted")).unwrap();
    assert_eq!(
        store.resolve_command("planted").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(
        store.resolve_command("missing").unwrap_err().kind(),
        ErrorKind::NotFound
    );
}

#[test]
fn certificate_bundle_keeps_only_pem_and_follows_the_store() {
    let fixture = Fixture::new();
    let store = fixture.store();
    let missing = fixture.root.join("missing");
    let certificates = fixture.root.join("cacerts");
    fs::create_dir(&certificates).unwrap();
    assert_eq!(store.certificate_bundle_from(&[&missing]).unwrap(), None);
    assert_eq!(
        store
            .certificate_bundle_from(&[&certificates])
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidData
    );

    let pem =
        |body: &str| format!("-----BEGIN CERTIFICATE-----\n{body}\n-----END CERTIFICATE-----");
    fs::write(
        certificates.join("aaaa0000.0"),
        format!("{}\nCertificate:\n    Data: text dump\n", pem("AAAA")),
    )
    .unwrap();
    let bundle = store
        .certificate_bundle_from(&[&missing, &certificates])
        .unwrap()
        .unwrap();
    let text = fs::read_to_string(&bundle).unwrap();
    assert!(text.starts_with("# Generated by Loam from "));
    assert!(text.ends_with(&format!("{}\n", pem("AAAA"))));
    assert!(!text.contains("text dump"));

    // An unchanged store reuses the bundle; a changed one rebuilds it.
    let modified = fs::metadata(&bundle).unwrap().modified().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    store.certificate_bundle_from(&[&certificates]).unwrap();
    assert_eq!(fs::metadata(&bundle).unwrap().modified().unwrap(), modified);
    fs::write(certificates.join("bbbb0000.0"), pem("BBBB")).unwrap();
    store.certificate_bundle_from(&[&certificates]).unwrap();
    let text = fs::read_to_string(&bundle).unwrap();
    assert!(text.contains("AAAA") && text.contains("BBBB"));
}

/// Copies the tool directory to a new path and deletes the old one, as an app update does.
fn move_tools(fixture: &Fixture) -> PathBuf {
    let moved = fixture.root.join("tools-moved");
    fs::create_dir(&moved).unwrap();
    for entry in fs::read_dir(&fixture.tools).unwrap() {
        let entry = entry.unwrap();
        fs::copy(entry.path(), moved.join(entry.file_name())).unwrap();
    }
    fs::remove_dir_all(&fixture.tools).unwrap();
    moved.canonicalize().unwrap()
}

#[test]
fn refresh_follows_a_moved_tool_directory() {
    let fixture = Fixture::new();
    fixture.add_tool("1.0");
    fixture.add_file("libloam_example_1.0_example-helper.so", "#!/bin/sh\n");
    let store = fixture.store();
    store.activate("example", "1.0").unwrap();
    assert!(!store.needs_refresh());

    let moved = move_tools(&fixture);
    let store = ToolStore::new(&moved, &fixture.state).unwrap();
    assert!(store.needs_refresh());
    assert!(store.resolve_command("example-helper").is_err());
    assert_eq!(store.refresh().unwrap(), Vec::<String>::new());
    assert!(!store.needs_refresh());
    assert_eq!(
        store.resolve_command("example-helper").unwrap(),
        moved.join("libloam_example_1.0_example-helper.so")
    );
    assert_eq!(
        fs::read_link(fixture.state.join("bin/example")).unwrap(),
        moved.join("libloam_example_1.0.so")
    );
}

#[test]
fn refresh_deactivates_a_tool_that_is_no_longer_installed() {
    let fixture = Fixture::new();
    fixture.add_tool("1.0");
    fixture.add_file("libloam_other_2.0.so", "#!/bin/sh\n");
    fixture.add_file("libloam_other_2.0_other-helper.so", "#!/bin/sh\n");
    let store = fixture.store();
    store.activate("example", "1.0").unwrap();
    store.activate("other", "2.0").unwrap();

    // Removing a split takes its files away.
    fs::remove_file(fixture.tools.join("libloam_other_2.0.so")).unwrap();
    fs::remove_file(fixture.tools.join("libloam_other_2.0_other-helper.so")).unwrap();
    assert_eq!(store.refresh().unwrap(), vec!["other".to_owned()]);
    assert!(!fixture.state.join("other.active").exists());
    assert!(fs::symlink_metadata(fixture.state.join("bin/other")).is_err());
    assert!(fs::symlink_metadata(fixture.state.join("bin/other-helper")).is_err());
    assert_eq!(
        store.resolve("example").unwrap(),
        fixture.tools.join("libloam_example_1.0.so")
    );
    assert_eq!(
        store.resolve("other").unwrap_err().kind(),
        ErrorKind::NotFound
    );
}

#[test]
fn cli_run_relinks_after_the_tool_directory_moves() {
    let fixture = Fixture::new();
    fixture.add_file(
        "libloam_example_1.0.so",
        "#!/bin/sh\nexec example-helper \"$@\"\n",
    );
    fixture.add_file(
        "libloam_example_1.0_example-helper.so",
        "#!/bin/sh\nprintf 'helper <%s>\\n' \"$@\"\n",
    );
    fixture.store().activate("example", "1.0").unwrap();
    let moved = move_tools(&fixture);
    let result = Command::new(env!("CARGO_BIN_EXE_loam"))
        .arg(&moved)
        .arg(&fixture.state)
        .args(["run", "example-helper", "argument"])
        .output()
        .unwrap();
    assert_eq!(result.stdout, b"helper <argument>\n", "{result:?}");

    let output = Command::new(env!("CARGO_BIN_EXE_loam"))
        .arg(&moved)
        .arg(&fixture.state)
        .arg("refresh")
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, b"");
}
