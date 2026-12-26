//! Update check and installation against GitHub Releases. Networking and code signatures are supplied by the caller.
use minimalad_core::Version;
use sha2::{Digest, Sha256};
use std::{
    fs, io,
    io::Read,
    path::{Path, PathBuf},
    process::Command,
};

pub const LATEST_URL: &str = "https://api.github.com/repos/xyufr/MinimalAD-mac/releases/latest";
const DOWNLOADS: &str = "https://github.com/xyufr/MinimalAD-mac/releases/download/";
const PAGES: &str = "https://github.com/xyufr/MinimalAD-mac/releases/";

#[derive(Clone, PartialEq, Debug)]
pub struct Release {
    pub version: Version,
    pub page: String,
    pub notes: String,
    pub download: Option<Download>,
}

/// A ZIP of the app that can be installed. GitHub computes the digest when the file is uploaded.
#[derive(Clone, PartialEq, Debug)]
pub struct Download {
    pub url: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug)]
pub enum Error {
    BadAnswer,
    UnknownVersion(String),
    /// A link leads outside the official repository.
    ForeignUrl,
    Checksum,
    Signature(String),
    Install(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::BadAnswer => f.write_str("Unexpected answer from GitHub."),
            Self::UnknownVersion(tag) => write!(f, "Unknown version: {tag}"),
            Self::ForeignUrl => f.write_str("Release URL is outside the official repository."),
            Self::Checksum => f.write_str("The download is damaged (SHA-256 does not match)."),
            Self::Signature(why) => write!(f, "The code signature was rejected: {why}"),
            Self::Install(why) => write!(f, "The update could not be installed: {why}"),
        }
    }
}
impl std::error::Error for Error {}

/// Parses the answer of [`LATEST_URL`]. `None` when it is not newer than `current`.
pub fn parse_release(json: &[u8], current: Version) -> Result<Option<Release>, Error> {
    let root: serde_json::Value = serde_json::from_slice(json).map_err(|_| Error::BadAnswer)?;
    let tag = root["tag_name"].as_str().ok_or(Error::BadAnswer)?;
    let version = Version::parse(tag).ok_or_else(|| Error::UnknownVersion(tag.into()))?;
    if version <= current {
        return Ok(None);
    }
    let page = root["html_url"].as_str().map_or_else(|| format!("{PAGES}tag/{tag}"), String::from);
    if !page.starts_with(PAGES) {
        return Err(Error::ForeignUrl);
    }
    let arch = if cfg!(target_arch = "aarch64") { "arm64" } else { "x86_64" };
    let empty = Vec::new();
    let download = root["assets"]
        .as_array()
        .unwrap_or(&empty)
        .iter()
        .filter_map(|asset| {
            let name = asset["name"].as_str()?;
            // Prefer this Mac's architecture, then universal, then the single ZIP of older releases.
            let rank = match name {
                n if !n.ends_with(".zip") => return None,
                n if n.contains(arch) => 0,
                n if n.contains("universal") => 1,
                n if n.contains("arm64") || n.contains("x86_64") => return None,
                _ => 2,
            };
            let url = asset["browser_download_url"].as_str().filter(|u| u.starts_with(DOWNLOADS))?;
            let sha256 = asset["digest"].as_str()?.strip_prefix("sha256:")?;
            let valid = sha256.len() == 64 && sha256.bytes().all(|b| b.is_ascii_hexdigit());
            let size = asset["size"].as_u64().unwrap_or(0);
            valid.then(|| (rank, Download { url: url.into(), size, sha256: sha256.into() }))
        })
        .min_by_key(|(rank, _)| *rank)
        .map(|(_, d)| d);
    Ok(Some(Release { version, page, notes: root["body"].as_str().unwrap_or_default().into(), download }))
}

pub fn sha256_hex(mut data: impl Read) -> io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buffer = vec![0; 1 << 16];
    loop {
        match data.read(&mut buffer)? {
            0 => break,
            n => hasher.update(&buffer[..n]),
        }
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Installs a downloaded ZIP over the running app bundle and returns the backup of the old one.
///
/// Order matters: checksum, unpack into a private folder on the same volume, signature check, then two renames.
/// If the second rename fails the first is undone, so there is a working app at `bundle` at every point.
pub fn install(
    zip: &Path,
    download: &Download,
    bundle: &Path,
    verify_signature: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<PathBuf, Error> {
    let fail = |what: &str, e: io::Error| Error::Install(format!("{what}: {e}"));
    let file = fs::File::open(zip).map_err(|e| fail("open", e))?;
    if !sha256_hex(file).map_err(|e| fail("read", e))?.eq_ignore_ascii_case(&download.sha256) {
        return Err(Error::Checksum);
    }
    let parent = bundle.parent().ok_or_else(|| Error::Install("no parent folder".into()))?;
    let staging = parent.join(format!(".MinimalAD-update-{}", std::process::id()));
    let _ = fs::remove_dir_all(&staging);
    fs::create_dir(&staging).map_err(|e| fail("staging folder", e))?;
    let result = (|| {
        // ditto ships with macOS and keeps the metadata that the code signature covers.
        let unpacked = Command::new("/usr/bin/ditto").args(["-x", "-k"]).arg(zip).arg(&staging).status();
        if !unpacked.is_ok_and(|s| s.success()) {
            return Err(Error::Install("the archive could not be unpacked".into()));
        }
        let fresh = staging.join("MinimalAD.app");
        let is_real_dir = fs::symlink_metadata(&fresh).is_ok_and(|m| m.is_dir());
        if !is_real_dir || !fresh.join("Contents/MacOS/MinimalAD").is_file() {
            return Err(Error::Install("the archive does not contain MinimalAD.app".into()));
        }
        verify_signature(&fresh).map_err(Error::Signature)?;
        let backup = backup_path(bundle);
        let _ = fs::remove_dir_all(&backup);
        fs::rename(bundle, &backup).map_err(|e| fail("backup", e))?;
        if let Err(e) = fs::rename(&fresh, bundle) {
            rollback(bundle).map_err(|r| fail("rollback", r))?;
            return Err(fail("replace", e));
        }
        Ok(backup)
    })();
    let _ = fs::remove_dir_all(&staging);
    result
}

fn backup_path(bundle: &Path) -> PathBuf {
    bundle.with_file_name(".MinimalAD-previous.app")
}

/// Puts the previous version back.
pub fn rollback(bundle: &Path) -> io::Result<()> {
    let backup = backup_path(bundle);
    if !backup.is_dir() {
        return Err(io::Error::from(io::ErrorKind::NotFound));
    }
    if bundle.exists() {
        fs::remove_dir_all(bundle)?;
    }
    fs::rename(backup, bundle)
}

/// Called after the new version has started successfully.
pub fn discard_backup(bundle: &Path) {
    let _ = fs::remove_dir_all(backup_path(bundle));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn json(assets: &str) -> Vec<u8> {
        format!(r#"{{"tag_name":"v2.1.0","body":"Notes","html_url":"{PAGES}tag/v2.1.0","assets":[{assets}]}}"#)
            .into_bytes()
    }
    fn asset(name: &str, base: &str) -> String {
        let sha = "a".repeat(64);
        format!(r#"{{"name":"{name}","browser_download_url":"{base}{name}","size":3,"digest":"sha256:{sha}"}}"#)
    }

    #[test]
    fn picks_the_right_asset() {
        let old = Version::new(2, 0, 0);
        let all = ["MinimalAD-mac-universal.zip", "MinimalAD-mac-arm64.zip", "MinimalAD-mac-x86_64.zip", "x.dmg"]
            .map(|n| asset(n, DOWNLOADS))
            .join(",");
        let release = parse_release(&json(&all), old).unwrap().unwrap();
        let arch = if cfg!(target_arch = "aarch64") { "arm64" } else { "x86_64" };
        assert!(release.download.unwrap().url.contains(arch));
        assert_eq!(release.notes, "Notes");
        assert_eq!(parse_release(&json(&all), Version::new(2, 1, 0)).unwrap(), None);
    }

    #[test]
    fn rejects_foreign_urls_and_garbage() {
        let old = Version::new(1, 0, 0);
        let foreign = asset("MinimalAD-mac-arm64.zip", "https://evil.example/");
        assert_eq!(parse_release(&json(&foreign), old).unwrap().unwrap().download, None);
        let page = br#"{"tag_name":"v3.0.0","html_url":"https://evil.example/"}"#;
        assert!(matches!(parse_release(page, old), Err(Error::ForeignUrl)));
        assert!(matches!(parse_release(b"<html>", old), Err(Error::BadAnswer)));
    }

    #[test]
    fn hashes() {
        assert_eq!(
            sha256_hex(&b"hello"[..]).unwrap(),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        );
    }

    fn app(dir: &Path, text: &str) -> PathBuf {
        let bundle = dir.join("MinimalAD.app");
        fs::create_dir_all(bundle.join("Contents/MacOS")).unwrap();
        fs::write(bundle.join("Contents/MacOS/MinimalAD"), text).unwrap();
        bundle
    }

    #[test]
    fn installs_and_rolls_back() {
        let dir = std::env::temp_dir().join(format!("minimalad-update-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let bundle = app(&dir.join("Applications"), "old");
        let new = app(&dir.join("new"), "new");
        let zip = dir.join("new.zip");
        let zipped = Command::new("/usr/bin/ditto").args(["-c", "-k", "--keepParent"]).arg(&new).arg(&zip).status();
        assert!(zipped.unwrap().success());
        let binary = bundle.join("Contents/MacOS/MinimalAD");
        let read = || fs::read_to_string(&binary).unwrap();
        let good = sha256_hex(fs::File::open(&zip).unwrap()).unwrap();
        let mut d = Download { url: String::new(), size: 0, sha256: "0".repeat(64) };

        assert!(matches!(install(&zip, &d, &bundle, |_| Ok(())), Err(Error::Checksum)));
        d.sha256 = good;
        assert!(matches!(install(&zip, &d, &bundle, |_| Err("no".into())), Err(Error::Signature(_))));
        assert_eq!(read(), "old", "a rejected update changes nothing");

        install(&zip, &d, &bundle, |_| Ok(())).unwrap();
        assert_eq!(read(), "new");
        rollback(&bundle).unwrap();
        assert_eq!(read(), "old");
        assert!(rollback(&bundle).is_err());
        assert_eq!(fs::read_dir(dir.join("Applications")).unwrap().count(), 1, "nothing is left behind");
        fs::remove_dir_all(dir).unwrap();
    }
}
