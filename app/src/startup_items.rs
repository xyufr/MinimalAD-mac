//! The page about programs that start by themselves.
use crate::shell::{app, App};
use minimalad_core::{Lang, K};
use minimalad_disk::delete;
use minimalad_platform_macos::{
    dialog, files,
    launchd::{self, Domain},
    on_main, signature,
};
use minimalad_startup::{
    default_folders, parse_overrides, read, set_enabled, Access, Item, Note, Overrides, Report, Signature, Source,
};
use std::{collections::HashMap, io, path::PathBuf};

/// Items are named by their file, because labels can repeat.
#[derive(Clone, PartialEq, Debug)]
pub enum Act {
    Refresh,
    HideApple,
    EnabledOnly,
    Select(PathBuf),
    Switch(PathBuf),
    Reveal(PathBuf),
    Remove(PathBuf),
}

pub struct State {
    pub report: Option<Report>,
    pub busy: bool,
    pub hide_apple: bool,
    pub enabled_only: bool,
    pub selected: Option<PathBuf>,
}

impl Default for State {
    fn default() -> Self {
        Self { report: None, busy: false, hide_apple: true, enabled_only: true, selected: None }
    }
}

/// The items to show, and how many disabled and how many of Apple are hidden.
pub fn visible(s: &State) -> (Vec<&Item>, usize, usize) {
    let all: Vec<&Item> = s.report.iter().flat_map(|r| &r.items).collect();
    let kept: Vec<&Item> = all.iter().copied().filter(|i| !s.hide_apple || !i.apple).collect();
    let mut rows: Vec<&Item> = kept.iter().copied().filter(|i| !s.enabled_only || i.enabled).collect();
    rows.sort_by_key(|i| !i.enabled);
    let hidden = (kept.len() - rows.len(), all.len() - kept.len());
    (rows, hidden.0, hidden.1)
}

/// Who may switch it. With administrator rights only plain labels are passed on.
pub fn access(i: &Item) -> Access {
    if i.access == Access::Admin && !launchd::is_plain_label(&i.name) {
        return Access::ReadOnly;
    }
    i.access
}

fn domain(i: &Item) -> Domain {
    if i.source == Source::SystemDaemon {
        Domain::System
    } else {
        Domain::User
    }
}

fn states(domain: Domain) -> HashMap<String, bool> {
    parse_overrides(&launchd::overrides(domain))
}

pub fn overrides() -> Overrides {
    Overrides { agents: states(Domain::User), daemons: states(Domain::System) }
}

/// Switches an item of all users. `prompt` is shown in the password window of macOS.
fn switch_as_admin(item: &Item, on: bool, prompt: &str) -> io::Result<()> {
    if !item.plist.exists() {
        return Err(io::ErrorKind::NotFound.into());
    }
    launchd::set_enabled_as_admin(domain(item), &item.name, on, prompt)?;
    // Not only what the command says: launchd has to know it.
    match states(domain(item)).get(&item.name) {
        Some(off) if *off != on => Ok(()),
        _ => Err(io::Error::other("launchd did not change")),
    }
}

/// Its program is gone, so the entry has no use any more.
pub fn is_orphan(i: &Item) -> bool {
    i.notes.contains(&Note::FileMissing) && !i.name.starts_with("com.apple.")
}

pub fn notes(i: &Item, lang: Lang) -> String {
    let text = |n: &Note| {
        lang.t(match n {
            Note::FileMissing => K::StartupNote_fileMissing,
            Note::FileUnknown => K::StartupNote_fileUnknown,
            Note::NotSigned => K::StartupNote_notSigned,
            Note::InvalidSignature => K::StartupNote_invalidSignature,
            Note::SignatureUnchecked => K::StartupNote_signatureUnchecked,
            Note::TempFolder => K::StartupNote_tempFolder,
            Note::NetworkFile => K::StartupNote_networkFile,
            Note::RunsCommand => K::StartupNote_runsCommand,
        })
    };
    i.notes.iter().map(text).collect::<Vec<_>>().join("; ")
}

pub fn publisher(i: &Item, lang: Lang) -> String {
    match &i.publisher {
        None => "—".into(),
        Some(p) => {
            let name = p.strip_prefix("Developer ID Application: ").unwrap_or(p);
            if i.signature == Signature::Valid {
                name.into()
            } else {
                lang.tf(K::StartupUnverifiedFmt, &[name.into()])
            }
        }
    }
}

impl App {
    pub(crate) fn startup_opened(&self) {
        let new = self.model.borrow().startup.report.is_none();
        if new {
            self.read_startup();
        }
    }

    fn startup_item(&self, file: &PathBuf) -> Option<Item> {
        self.model.borrow().startup.report.iter().flat_map(|r| &r.items).find(|i| i.plist == *file).cloned()
    }

    pub(crate) fn startup(&self, act: Act) {
        match act {
            Act::Refresh => self.read_startup(),
            Act::HideApple => {
                let s = &mut self.model.borrow_mut().startup;
                s.hide_apple = !s.hide_apple;
            }
            Act::EnabledOnly => {
                let s = &mut self.model.borrow_mut().startup;
                s.enabled_only = !s.enabled_only;
            }
            Act::Select(file) => {
                let s = &mut self.model.borrow_mut().startup;
                s.selected = if s.selected.as_ref() == Some(&file) { None } else { Some(file) };
            }
            Act::Reveal(file) => {
                let program = self.startup_item(&file).and_then(|i| i.file).filter(|f| f.exists());
                match program.or(Some(file).filter(|f| f.exists())) {
                    Some(path) => dialog::reveal(&path),
                    None => self.say(K::StartupFileGone, ""),
                }
            }
            Act::Switch(file) => {
                if let Some(item) = self.startup_item(&file) {
                    self.switch_startup(item);
                }
            }
            Act::Remove(file) => {
                if let Some(item) = self.startup_item(&file).filter(is_orphan) {
                    self.remove_startup(&item);
                }
            }
        }
        self.redraw_all();
    }

    /// Reads the folders and checks signatures in the background.
    fn read_startup(&self) {
        if std::mem::replace(&mut self.model.borrow_mut().startup.busy, true) {
            return;
        }
        self.redraw_page();
        std::thread::spawn(|| {
            let home = minimalad_config::home();
            let report = read(&default_folders(&home), &home, &overrides(), signature::inspect);
            on_main(move || {
                let Some(app) = app() else { return };
                {
                    let s = &mut app.model.borrow_mut().startup;
                    s.busy = false;
                    s.selected = s.selected.take().filter(|p| report.items.iter().any(|i| i.plist == *p));
                    s.report = Some(report);
                }
                app.redraw_all();
            });
        });
    }

    fn switch_startup(&self, item: Item) {
        let access = access(&item);
        {
            let s = &mut self.model.borrow_mut().startup;
            if s.busy || access == Access::ReadOnly {
                return;
            }
            s.busy = true;
        }
        let on = !item.enabled;
        let key = if on { K::StartupAdminEnableFmt } else { K::StartupAdminDisableFmt };
        let prompt = self.model.borrow().lang().tf(key, &[(&item.name).into()]);
        if access == Access::Admin {
            self.say(K::StartupAdminWaitingFmt, &item.name);
        }
        std::thread::spawn(move || {
            let result = if access == Access::Admin {
                switch_as_admin(&item, on, &prompt)
            } else {
                set_enabled(&item, on).inspect(|()| {
                    launchd::set_enabled(&item.name, on);
                })
            };
            on_main(move || {
                let Some(app) = app() else { return };
                let key = {
                    let s = &mut app.model.borrow_mut().startup;
                    s.busy = false;
                    let shown = s.report.iter_mut().flat_map(|r| &mut r.items).find(|i| i.plist == item.plist);
                    if let (Ok(()), Some(i)) = (&result, shown) {
                        i.enabled = on;
                    }
                    match result {
                        Ok(()) if on => K::StartupEnabledFmt,
                        Ok(()) if s.enabled_only => K::StartupDisabledHiddenFmt,
                        Ok(()) => K::StartupDisabledFmt,
                        Err(e) if e.kind() == io::ErrorKind::Interrupted => K::StartupSwitchCanceledFmt,
                        Err(e) if e.kind() == io::ErrorKind::NotFound => K::StartupSwitchNotFoundFmt,
                        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => K::StartupSwitchNeedsAdminFmt,
                        Err(_) => K::StartupSwitchFailedFmt,
                    }
                };
                app.say(key, &item.name);
                app.redraw_all();
            });
        });
    }

    /// Moves an entry of the user to the Trash. For entries of all users Finder asks for an administrator itself.
    fn remove_startup(&self, item: &Item) {
        let lang = self.model.borrow().lang();
        if item.source != Source::UserAgent {
            let buttons = [lang.t(K::StartupOpenLocation), lang.t(K::ShotCancel)];
            let title = lang.t(K::StartupDeleteConfirmTitle);
            if dialog::ask(self.mtm, title, lang.t(K::StartupDeleteInFinder), &buttons, false) == 0 {
                dialog::reveal(&item.plist);
            }
            return;
        }
        let place = item.plist.to_string_lossy().into_owned();
        let question = lang.tf(K::StartupDeleteConfirmFmt, &[(&item.name).into(), (&place).into()]);
        let buttons = [lang.t(K::DiskTrashAction), lang.t(K::ShotCancel)];
        if dialog::ask(self.mtm, lang.t(K::StartupDeleteConfirmTitle), &question, &buttons, false) != 0 {
            return;
        }
        let out = delete::remove_allowed(&[place], &crate::disk::home(), files::move_to_trash);
        if let Some((_, why)) = out.failed.first() {
            return self.say(K::StartupDeleteFailedFmt, why);
        }
        if let Some(r) = &mut self.model.borrow_mut().startup.report {
            r.items.retain(|i| i.plist != item.plist);
        }
        self.say(K::StartupDeletedFmt, &item.name);
    }
}
