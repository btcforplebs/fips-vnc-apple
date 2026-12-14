//! The rig's node key on disk. The host's npub is what clients allow-list, so
//! it must survive restarts: the key lives in a durable place by default (not
//! /tmp, which macOS purges), is made only when the file does not exist, and
//! any other read problem stops the rig instead of minting a new npub (the
//! same rule as the app's Keychain key, Tron S1).

use anyhow::{Context, Result, bail};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

/// `~/Library/Application Support/FIPS VNC/<name>`.
pub fn default_path(name: &str) -> Result<PathBuf> {
    let home = std::env::var_os("HOME").context("HOME is not set; pass a key file")?;
    Ok(PathBuf::from(home).join("Library/Application Support/FIPS VNC").join(name))
}

/// Read the nsec at `path`, or create it (mode 0600) when there is none.
pub fn load_or_create(path: &Path, generate: impl FnOnce() -> String) -> Result<String> {
    match std::fs::read_to_string(path) {
        Ok(k) => {
            let k = k.trim().to_owned();
            if !k.starts_with("nsec1") {
                bail!("{} holds no nsec; refusing to replace it (that would change this node's npub)", path.display());
            }
            Ok(k)
        }
        Err(e) if e.kind() == ErrorKind::NotFound => {
            if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
                std::fs::create_dir_all(dir).with_context(|| format!("making {}", dir.display()))?;
            }
            let k = generate();
            // create_new: never clobber a key another run wrote meanwhile.
            let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
                .with_context(|| format!("creating {}", path.display()))?;
            f.write_all(k.as_bytes())?;
            f.sync_all()?;
            Ok(k)
        }
        Err(e) => Err(e).with_context(|| format!("can't read {}; refusing to make a new key", path.display())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("fipsvnc-keyfile-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn made_once_then_same_key_after_restart() {
        let d = dir("restart");
        let p = d.join("sub/host.nsec");
        let a = load_or_create(&p, || "nsec1first".into()).unwrap();
        let b = load_or_create(&p, || "nsec1second".into()).unwrap();
        assert_eq!(a, "nsec1first");
        assert_eq!(b, a, "a restart keeps the npub");
        assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn unreadable_or_junk_file_is_never_replaced() {
        let d = dir("junk");
        std::fs::create_dir_all(&d).unwrap();
        let junk = d.join("junk.nsec");
        std::fs::write(&junk, "garbage").unwrap();
        assert!(load_or_create(&junk, || "nsec1new".into()).is_err());
        assert_eq!(std::fs::read_to_string(&junk).unwrap(), "garbage");
        // A directory where the file should be: a read error that isn't NotFound.
        let isdir = d.join("isdir");
        std::fs::create_dir_all(&isdir).unwrap();
        assert!(load_or_create(&isdir, || "nsec1new".into()).is_err());
        let _ = std::fs::remove_dir_all(&d);
    }
}
