//! Reads LaunchAgents and LaunchDaemons and switches those of the user. Files are never removed here.
use plist::{Dictionary, Value};
use std::{
    collections::HashMap,
    fs, io,
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Source {
    UserAgent,
    GlobalAgent,
    SystemDaemon,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Signature {
    #[default]
    NotChecked,
    Valid,
    Unsigned,
    Invalid,
    Error,
}

/// Who may switch an item.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Access {
    /// Items of Apple, and files the user cannot change in their own folder.
    ReadOnly,
    User,
    /// Items of all users.
    Admin,
}

/// Labels to "is disabled", from `parse_overrides`. launchd keeps agents and daemons apart.
#[derive(Clone, Debug, Default)]
pub struct Overrides {
    pub agents: HashMap<String, bool>,
    pub daemons: HashMap<String, bool>,
}

/// Facts worth a look. Not a verdict about malware.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Note {
    FileMissing,
    FileUnknown,
    NotSigned,
    InvalidSignature,
    SignatureUnchecked,
    TempFolder,
    NetworkFile,
    RunsCommand,
}

#[derive(Clone, PartialEq, Debug)]
pub struct Item {
    pub name: String,
    pub command: String,
    pub file: Option<PathBuf>,
    pub plist: PathBuf,
    pub source: Source,
    pub enabled: bool,
    pub signature: Signature,
    pub publisher: Option<String>,
    pub notes: Vec<Note>,
    pub apple: bool,
    pub access: Access,
}

#[derive(Clone, PartialEq, Debug)]
pub struct ReadError {
    pub location: PathBuf,
    pub denied: bool,
    pub message: String,
}

#[derive(Clone, PartialEq, Debug, Default)]
pub struct Report {
    pub items: Vec<Item>,
    pub errors: Vec<ReadError>,
}

const RUNNERS: [&str; 14] = [
    "sh",
    "bash",
    "zsh",
    "dash",
    "csh",
    "tcsh",
    "fish",
    "osascript",
    "python",
    "python3",
    "perl",
    "ruby",
    "node",
    "curl",
];

pub fn default_folders(home: &Path) -> Vec<(PathBuf, Source)> {
    vec![
        (home.join("Library/LaunchAgents"), Source::UserAgent),
        ("/Library/LaunchAgents".into(), Source::GlobalAgent),
        ("/Library/LaunchDaemons".into(), Source::SystemDaemon),
    ]
}

/// `check` returns the signature and publisher of a program or app.
pub fn read(
    folders: &[(PathBuf, Source)],
    home: &Path,
    overrides: &Overrides,
    mut check: impl FnMut(&Path) -> (Signature, Option<String>),
) -> Report {
    let mut report = Report::default();
    let mut signatures: HashMap<PathBuf, (Signature, Option<String>)> = HashMap::new();
    for (folder, source) in folders {
        let entries = match fs::read_dir(folder) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => {
                let denied = e.kind() == io::ErrorKind::PermissionDenied;
                report.errors.push(ReadError { location: folder.clone(), denied, message: e.to_string() });
                continue;
            }
        };
        for path in entries.flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|e| e == "plist")) {
            let Some(Value::Dictionary(dict)) = Value::from_file(&path).ok() else { continue };
            let (mut item, target) = parse(&dict, path, *source, home);
            let states = if *source == Source::SystemDaemon { &overrides.daemons } else { &overrides.agents };
            if let Some(off) = states.get(&item.name) {
                item.enabled = !off;
            }
            if let Some(target) = target {
                let (state, publisher) = signatures.entry(target).or_insert_with_key(|target| check(target)).clone();
                item.signature = state;
                item.publisher = publisher;
                item.notes.extend(match state {
                    Signature::Unsigned => Some(Note::NotSigned),
                    Signature::Invalid => Some(Note::InvalidSignature),
                    Signature::Error => Some(Note::SignatureUnchecked),
                    Signature::Valid | Signature::NotChecked => None,
                });
            }
            item.apple = item.name.starts_with("com.apple.") && item.notes.is_empty();
            report.items.push(item);
        }
    }
    report.items.sort_by_cached_key(|i| (i.name.to_lowercase(), i.plist.clone()));
    report
}

/// The item, and what to check the signature of: the app around the program, or the program itself.
fn parse(dict: &Dictionary, plist: PathBuf, source: Source, home: &Path) -> (Item, Option<PathBuf>) {
    let text = |key: &str| dict.get(key).and_then(Value::as_string).map(str::trim).filter(|s| !s.is_empty());
    let args: Vec<&str> = dict
        .get("ProgramArguments")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_string).collect())
        .unwrap_or_default();
    let program = text("Program");
    let fallback = plist.file_stem().unwrap_or_default().to_string_lossy();
    let name = text("Label").unwrap_or(&fallback).to_string();
    let mut notes = Vec::new();
    let mut target = None;
    let file = program.or(args.first().copied().filter(|a| !a.is_empty())).map(|raw| {
        let path = raw.strip_prefix("~/").map_or_else(|| PathBuf::from(raw), |rest| home.join(rest));
        let base = path.file_name().unwrap_or_default().to_string_lossy().to_lowercase();
        if RUNNERS.contains(&base.as_str()) || base == "wget" {
            notes.push(Note::RunsCommand);
        }
        let temp = [Path::new("/tmp"), Path::new("/private/tmp"), Path::new("/var/tmp"), Path::new("/private/var/tmp")];
        if temp.iter().any(|t| path.starts_with(t)) || path.starts_with(std::env::temp_dir()) {
            notes.push(Note::TempFolder);
        }
        // Files on other volumes are not touched: a sleeping disk or a lost server would block for a long time.
        if path.starts_with("/Volumes") {
            notes.push(Note::NetworkFile);
        } else if path.exists() {
            target = Some(app_around(&path).unwrap_or_else(|| path.clone()));
        } else {
            notes.push(Note::FileMissing);
        }
        path
    });
    if file.is_none() {
        notes.push(Note::FileUnknown);
    }
    let item = Item {
        command: if args.is_empty() { program.unwrap_or_default().into() } else { args.join(" ") },
        enabled: !dict.get("Disabled").and_then(Value::as_boolean).unwrap_or(false),
        access: match source {
            _ if name.starts_with("com.apple.") => Access::ReadOnly,
            Source::UserAgent if !writable(&plist) => Access::ReadOnly,
            Source::UserAgent => Access::User,
            Source::GlobalAgent | Source::SystemDaemon => Access::Admin,
        },
        signature: Signature::NotChecked,
        publisher: None,
        apple: false,
        name,
        file,
        plist,
        source,
        notes,
    };
    (item, target)
}

fn app_around(path: &Path) -> Option<PathBuf> {
    let apps: Vec<&Path> = path.ancestors().skip(1).filter(|a| a.extension().is_some_and(|e| e == "app")).collect();
    apps.last().map(|a| a.to_path_buf())
}

fn writable(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return false };
    // SAFETY: `path` is a valid C string.
    unsafe { libc::access(path.as_ptr(), libc::W_OK) == 0 }
}

/// Reads the output of `launchctl print-disabled`: label to "is disabled".
pub fn parse_overrides(output: &str) -> HashMap<String, bool> {
    let parse = |line: &str| {
        let (label, value) = line.trim().strip_prefix('"')?.split_once("\" => ")?;
        let value = value.trim().to_lowercase();
        let on = |words: [&str; 2]| words.iter().any(|w| value.starts_with(w));
        let disabled = if on(["true", "disabled"]) {
            true
        } else if on(["false", "enabled"]) {
            false
        } else {
            return None;
        };
        Some((label.to_string(), disabled))
    };
    output.lines().filter_map(parse).collect()
}

/// Sets the `Disabled` key of a LaunchAgent of the user and keeps everything else, including the file format.
/// Does not stop a running program. The caller also tells `launchctl`.
pub fn set_enabled(item: &Item, enabled: bool) -> io::Result<()> {
    if item.source != Source::UserAgent || !writable(&item.plist) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let data = fs::read(&item.plist)?;
    let mut value = Value::from_reader(io::Cursor::new(&data)).map_err(io::Error::other)?;
    let dict = value.as_dictionary_mut().ok_or(io::ErrorKind::InvalidData)?;
    dict.insert("Disabled".into(), Value::Boolean(!enabled));
    if enabled && !dict.contains_key("RunAtLoad") && !dict.contains_key("KeepAlive") {
        dict.insert("RunAtLoad".into(), Value::Boolean(true));
    }
    let mut out = Vec::new();
    if data.starts_with(b"bplist") { value.to_writer_binary(&mut out) } else { value.to_writer_xml(&mut out) }
        .map_err(io::Error::other)?;
    // Written next to the file and renamed over it, so a crash cannot leave half a file.
    let temp = item.plist.with_extension("plist.minimalad-new");
    fs::write(&temp, out)?;
    fs::set_permissions(&temp, fs::metadata(&item.plist)?.permissions())?;
    fs::rename(temp, &item.plist)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dict(pairs: &[(&str, Value)]) -> Value {
        Value::Dictionary(pairs.iter().map(|(k, v)| (k.to_string(), v.clone())).collect())
    }

    #[test]
    fn reads_and_switches_agents() {
        let dir = std::env::temp_dir().join(format!("minimalad-test-startup-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let args = |a: &[&str]| Value::Array(a.iter().map(|s| Value::String(s.to_string())).collect());
        let demo = [
            ("Label", Value::String("com.example.demo".into())),
            ("ProgramArguments", args(&["/bin/sh", "-c", "echo hi"])),
            ("RunAtLoad", Value::Boolean(true)),
            ("Disabled", Value::Boolean(false)),
        ];
        dict(&demo).to_file_xml(dir.join("com.example.demo.plist")).unwrap();
        let gone = [("Program", Value::String("/nowhere/tool".into()))];
        dict(&gone).to_file_binary(dir.join("Orphan.plist")).unwrap();
        fs::write(dir.join("broken.plist"), "nonsense").unwrap();

        let folders = [(dir.clone(), Source::UserAgent), (dir.join("missing"), Source::GlobalAgent)];
        let mut checked = Vec::new();
        let list = |checked: &mut Vec<PathBuf>, overrides: &Overrides| {
            let check = |p: &Path| {
                checked.push(p.into());
                (Signature::Valid, Some("Apple".to_string()))
            };
            read(&folders, Path::new("/Users/tester"), overrides, check)
        };
        let report = list(&mut checked, &Overrides::default());
        assert!(report.errors.is_empty());
        let [item, orphan] = &report.items[..] else { panic!("{report:?}") };
        assert_eq!((item.name.as_str(), item.command.as_str()), ("com.example.demo", "/bin/sh -c echo hi"));
        assert!(item.enabled && item.access == Access::User && item.notes == [Note::RunsCommand]);
        assert_eq!((orphan.name.as_str(), &orphan.notes[..]), ("Orphan", &[Note::FileMissing][..]));
        assert_eq!(checked, [PathBuf::from("/bin/sh")]);

        for item in &report.items {
            set_enabled(item, false).unwrap();
            let again = Value::from_file(&item.plist).unwrap();
            assert_eq!(again.as_dictionary().unwrap()["Disabled"], Value::Boolean(true));
        }
        assert!(list(&mut checked, &Overrides::default()).items.iter().all(|i| !i.enabled));
        assert!(fs::read(&orphan.plist).unwrap().starts_with(b"bplist"), "format is kept");
        let agents = HashMap::from([("com.example.demo".to_string(), false)]);
        let overrides = Overrides { agents, ..Default::default() };
        assert!(list(&mut checked, &overrides).items[0].enabled, "launchctl wins");
        set_enabled(orphan, true).unwrap();
        let value = Value::from_file(&orphan.plist).unwrap();
        assert_eq!(value.as_dictionary().unwrap()["RunAtLoad"], Value::Boolean(true));

        let daemon = Item { source: Source::SystemDaemon, ..item.clone() };
        assert!(set_enabled(&daemon, false).is_err());
    }

    #[test]
    fn daemons_have_a_state_of_their_own() {
        let dir = std::env::temp_dir().join(format!("minimalad-test-daemons-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        for label in ["com.example.tool", "com.apple.tool"] {
            let item = [("Label", Value::String(label.into())), ("Program", Value::String("/usr/bin/true".into()))];
            dict(&item).to_file_xml(dir.join(format!("{label}.plist"))).unwrap();
        }
        let off = HashMap::from([("com.example.tool".to_string(), true)]);
        let list = |source, overrides: &Overrides| {
            read(&[(dir.clone(), source)], Path::new("/Users/tester"), overrides, |_| (Signature::Valid, None)).items
        };
        let agents = Overrides { agents: off.clone(), ..Default::default() };
        let daemons = Overrides { daemons: off, ..Default::default() };
        for (source, own, other) in
            [(Source::SystemDaemon, &daemons, &agents), (Source::GlobalAgent, &agents, &daemons)]
        {
            let items = list(source, own);
            assert_eq!([items[0].access, items[1].access], [Access::ReadOnly, Access::Admin]);
            assert!(!items[1].enabled && list(source, other)[1].enabled, "{source:?}");
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn launchctl_output() {
        let map = parse_overrides(
            "disabled services = {\n\t\"com.a\" => true\n\t\"com.b\" => enabled\n\t\"com.c\" => disabled\n\tx\n}",
        );
        assert_eq!(map, HashMap::from([("com.a".into(), true), ("com.b".into(), false), ("com.c".into(), true)]));
    }

    #[test]
    fn outermost_app_is_checked() {
        let path = Path::new("/Applications/A.app/Contents/Library/B.app/Contents/MacOS/b");
        assert_eq!(app_around(path), Some("/Applications/A.app".into()));
        assert_eq!(app_around(Path::new("/usr/bin/true")), None);
    }
}
