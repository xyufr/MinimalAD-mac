//! Which startup items may start, as launchd keeps it.
use std::{io, process::Command};

/// Where launchd keeps the state of an item.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Domain {
    /// Agents, for the user who is signed in.
    User,
    /// Daemons, for the whole Mac.
    System,
}

impl Domain {
    fn name(self) -> String {
        match self {
            // SAFETY: takes no arguments and cannot fail.
            Self::User => format!("gui/{}", unsafe { libc::getuid() }),
            Self::System => "system".into(),
        }
    }
}

/// The values are arguments and never part of the script, and `quoted form` keeps them out of the shell.
/// `$RIGHTS` is left out in the test.
const SCRIPT: &str = "on run argv
set c to quoted form of item 1 of argv & \" \" & quoted form of item 2 of argv & \" \" & quoted form of item 3 of argv
do shell script c $RIGHTS
end run";
const RIGHTS: &str = "with prompt (item 4 of argv) with administrator privileges";
/// What AppleScript reports when the user cancels.
const CANCELED: &str = "(-128)";

fn launchctl(args: &[&str]) -> Option<String> {
    let out = Command::new("/bin/launchctl").args(args).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// What `launchctl print-disabled` says. Needs no rights.
pub fn overrides(domain: Domain) -> String {
    launchctl(&["print-disabled", &domain.name()]).unwrap_or_default()
}

fn verb(on: bool) -> &'static str {
    if on {
        "enable"
    } else {
        "disable"
    }
}

/// Tells launchd whether an agent of this user may start.
pub fn set_enabled(label: &str, on: bool) -> bool {
    launchctl(&[verb(on), &format!("{}/{label}", Domain::User.name())]).is_some()
}

/// Letters, digits, dots, dashes and underscores. Nothing else is ever passed on with administrator rights.
pub fn is_plain_label(label: &str) -> bool {
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"._-".contains(&b);
    (1..=200).contains(&label.len()) && !label.starts_with(['-', '.']) && label.bytes().all(plain)
}

/// Lets an administrator allow the change in a window of macOS, which shows `prompt`. This app never sees the
/// password. macOS keeps such a permission for the process that asked, and each call uses a new one, so it asks
/// every time. Blocks until the user has answered.
pub fn set_enabled_as_admin(domain: Domain, label: &str, on: bool, prompt: &str) -> io::Result<()> {
    if !is_plain_label(label) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let target = format!("{}/{label}", domain.name());
    run_script(RIGHTS, &["/bin/launchctl", verb(on), &target, prompt]).map(drop)
}

fn run_script(rights: &str, args: &[&str; 4]) -> io::Result<String> {
    let script = SCRIPT.replace("$RIGHTS", rights);
    let out = Command::new("/usr/bin/osascript").args(["-e", &script, "--"]).args(args).output()?;
    if out.status.success() {
        return Ok(String::from_utf8_lossy(&out.stdout).trim_end().into());
    }
    let why = String::from_utf8_lossy(&out.stderr).trim().to_string();
    Err(if why.ends_with(CANCELED) { io::ErrorKind::Interrupted.into() } else { io::Error::other(why) })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn script_passes_values_unchanged() {
        let nasty = r#"a'b"c $(id) `id` \ ; & é"#;
        let out = run_script("", &["/bin/echo", nasty, "-x", "unused"]).unwrap();
        assert_eq!(out, format!("{nasty} -x"));
        assert!(run_script("", &["/usr/bin/false", "", "", ""]).is_err());
    }

    #[test]
    fn canceling_is_recognized() {
        let script = "error number -128";
        let out = Command::new("/usr/bin/osascript").args(["-e", script]).output().unwrap();
        assert!(String::from_utf8_lossy(&out.stderr).trim().ends_with(CANCELED), "{out:?}");
    }

    /// Only compiles it: running it would ask for a password.
    #[test]
    fn script_with_rights_is_valid() {
        let file = std::env::temp_dir().join(format!("minimalad-test-{}.scpt", std::process::id()));
        let script = SCRIPT.replace("$RIGHTS", RIGHTS);
        let out = Command::new("/usr/bin/osacompile").arg("-o").arg(&file).args(["-e", &script]).output().unwrap();
        assert!(out.status.success(), "{out:?}");
        std::fs::remove_file(file).unwrap();
    }

    #[test]
    fn only_plain_labels() {
        assert!(is_plain_label("com.example.My-Tool_2"));
        for bad in ["", "a b", "a/b", "../a", "-x", "a;b", "a\nb", "a'b", "é"] {
            assert!(!is_plain_label(bad), "{bad:?}");
            let refused = set_enabled_as_admin(Domain::System, bad, true, "").unwrap_err();
            assert_eq!(refused.kind(), io::ErrorKind::InvalidInput);
        }
    }

    #[test]
    fn reads_both_domains() {
        for domain in [Domain::User, Domain::System] {
            assert!(overrides(domain).contains("disabled services"), "{domain:?}");
        }
    }
}
