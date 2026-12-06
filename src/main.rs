// SPDX-License-Identifier: GPL-3.0-only

use loam::ToolStore;
use std::env;
use std::ffi::OsString;
use std::io;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{self, Command};

const USAGE: &str = "Usage: loam TOOL_DIR STATE_DIR activate NAME VERSION\n       loam TOOL_DIR STATE_DIR resolve NAME\n       loam TOOL_DIR STATE_DIR run COMMAND [ARGUMENTS...]\n       loam TOOL_DIR STATE_DIR certificates\n       loam TOOL_DIR STATE_DIR refresh";

fn main() {
    match run(std::env::args_os().skip(1).collect()) {
        Ok(()) => {}
        Err(error) => {
            eprintln!("loam: {error}");
            process::exit(1);
        }
    }
}

fn run(args: Vec<OsString>) -> io::Result<()> {
    if args.len() == 1 && (args[0] == "--help" || args[0] == "-h") {
        println!("{USAGE}");
        return Ok(());
    }
    if let [tool_dir, state_dir, action] = args.as_slice() {
        let store = ToolStore::new(PathBuf::from(tool_dir), PathBuf::from(state_dir))?;
        if action == "refresh" {
            // Name each tool whose version is no longer installed, so the caller can tell the user.
            for name in store.refresh()? {
                println!("deactivated {name}");
            }
            return Ok(());
        }
        if action != "certificates" {
            return Err(usage_error());
        }
        let bundle = store.certificate_bundle()?.ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "no Android certificate store")
        })?;
        println!("{}", bundle.display());
        return Ok(());
    }
    let [tool_dir, state_dir, action, name, rest @ ..] = args.as_slice() else {
        return Err(usage_error());
    };
    let name = name.to_str().ok_or_else(usage_error)?;
    let store = ToolStore::new(PathBuf::from(tool_dir), PathBuf::from(state_dir))?;
    match (action.to_str(), rest) {
        (Some("activate"), [version]) => {
            store.activate(name, version.to_str().ok_or_else(usage_error)?)?;
        }
        (Some("resolve"), []) => println!("{}", store.resolve(name)?.display()),
        (Some("run"), _) => {
            // The app moved, for example after an update: point the links at the new directory.
            if store.needs_refresh() {
                store.refresh()?;
            }
            let mut command = Command::new(store.resolve_command(name)?);
            // Tools that start helpers by name, such as Git, find the active versions first.
            let mut path = vec![store.bin_dir()];
            path.extend(env::var_os("PATH").iter().flat_map(env::split_paths));
            command.env("PATH", env::join_paths(path).map_err(io::Error::other)?);
            // OpenSSL-based tools read trusted certificates from SSL_CERT_FILE. Keep a
            // caller's own choice.
            if env::var_os("SSL_CERT_FILE").is_none() {
                match store.certificate_bundle() {
                    Ok(Some(bundle)) => {
                        command.env("SSL_CERT_FILE", bundle);
                    }
                    Ok(None) => {}
                    Err(error) => eprintln!("loam: no certificate bundle: {error}"),
                }
            }
            // Replace Loam so the tool receives terminal signals and returns its own exit status.
            return Err(command.arg0(name).args(rest).exec());
        }
        _ => return Err(usage_error()),
    }
    Ok(())
}

fn usage_error() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, USAGE)
}
