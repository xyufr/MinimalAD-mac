//! Looking for a new version, and installing it once the user agreed.
use crate::{
    model::Update,
    shell::{app, App},
};
use minimalad_core::{fmt, Version, K};
use minimalad_platform_macos::{dialog, is_bundled, net, on_main, on_main_after, signature};
use minimalad_updater::{Download, Release};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};

fn bundle() -> PathBuf {
    objc2_foundation::NSBundle::mainBundle().bundlePath().to_string().into()
}

/// Runs on a background thread.
fn install(zip: &Path, download: &Download, bundle: &Path, other_signer: &str) -> Result<(), String> {
    let check = |new: &Path| signature::is_successor(new, bundle).then_some(()).ok_or_else(|| other_signer.into());
    let result = minimalad_updater::install(zip, download, bundle, check);
    result.map(|_| ()).map_err(|e| e.to_string())
}

impl App {
    pub(crate) fn check_updates(&self) {
        {
            let mut m = self.model.borrow_mut();
            if matches!(m.update, Update::Checking | Update::Downloading(..) | Update::Installing) {
                return;
            }
            m.update = Update::Checking;
        }
        self.redraw_all();
        net::get(minimalad_updater::LATEST_URL, |answer| {
            on_main(move || {
                let Some(app) = app() else { return };
                let parsed = answer.and_then(|json| {
                    minimalad_updater::parse_release(&json, Version::current()).map_err(|e| e.to_string())
                });
                app.model.borrow_mut().update = match parsed {
                    Ok(Some(release)) => Update::Available(release),
                    Ok(None) => Update::Latest,
                    Err(e) => {
                        app.say(K::UpdateFailedFmt, &e);
                        Update::Failed(e)
                    }
                };
                app.redraw_all();
            });
        });
    }

    /// Asks whether to install the version that was found. Nothing is downloaded before the user agrees.
    pub(crate) fn offer_update(&self) {
        let Update::Available(release) = self.model.borrow().update.clone() else { return };
        // A development build has no bundle to replace, and a release without a checksum is not installed.
        let Some(download) = release.download.clone().filter(|_| is_bundled()) else {
            return dialog::open_url(&release.page);
        };
        let lang = self.model.borrow().lang();
        let title = lang.tf(K::UpdateInstallTitleFmt, &[release.version.to_string().into()]);
        let size = fmt::file_size(download.size as i64);
        let text = lang.tf(K::UpdateInstallTextFmt, &[size.into()]);
        let notes: String = release.notes.chars().take(1200).collect();
        let text = format!("{text}\n\n{}", notes.trim());
        let buttons = [lang.t(K::UpdateInstall), lang.t(K::UpdateNotes), lang.t(K::UpdateLater)];
        match dialog::ask(self.mtm, &title, text.trim(), &buttons, false) {
            0 => self.download_update(release, download),
            1 => dialog::open_url(&release.page),
            _ => {}
        }
    }

    pub(crate) fn cancel_update(&self) {
        if let Some(download) = self.download.take() {
            download.cancel();
        }
        let mut m = self.model.borrow_mut();
        if let Update::Downloading(_, release) = &m.update {
            m.update = Update::Available(release.clone());
        }
        drop(m);
        self.redraw_all();
    }

    fn download_update(&self, release: Release, download: Download) {
        let zip = std::env::temp_dir().join(format!("minimalad-update-{}.zip", std::process::id()));
        self.model.borrow_mut().update = Update::Downloading(0, release);
        let (target, info) = (zip.clone(), download.clone());
        let task = net::download(&download.url, zip, move |result| {
            let (zip, info) = (target.clone(), info.clone());
            on_main(move || {
                if let Some(app) = app() {
                    app.update_downloaded(result, zip, info);
                }
            });
        });
        self.download.replace(task);
        self.show_download(download.size);
        self.redraw_all();
    }

    /// Shows how far the download is, a few times per second.
    fn show_download(&self, size: u64) {
        let received = self.download.borrow().as_ref().map(net::Download::received);
        let Some(received) = received else { return };
        if let Update::Downloading(percent, _) = &mut self.model.borrow_mut().update {
            *percent = (received * 100 / size.max(1)).min(100) as u8;
        }
        self.redraw_all();
        on_main_after(Duration::from_millis(250), move || {
            if let Some(app) = app() {
                app.show_download(size);
            }
        });
    }

    fn update_downloaded(&self, result: Result<(), String>, zip: PathBuf, info: Download) {
        // Nothing is left to do after a cancel.
        if self.download.take().is_none() {
            let _ = std::fs::remove_file(zip);
            return;
        }
        let Update::Downloading(_, release) = self.model.borrow().update.clone() else { return };
        self.model.borrow_mut().update = Update::Installing;
        self.redraw_all();
        let other_signer = self.model.borrow().t(K::UpdateOtherSigner);
        std::thread::spawn(move || {
            let result = result.and_then(|()| install(&zip, &info, &bundle(), other_signer));
            let _ = std::fs::remove_file(zip);
            on_main(move || {
                let Some(app) = app() else { return };
                match result {
                    Ok(()) => app.relaunch(),
                    Err(e) => {
                        app.model.borrow_mut().update = Update::Available(release);
                        app.say(K::UpdateInstallFailedFmt, &e);
                        app.redraw_all();
                    }
                }
            });
        });
    }

    /// The version before an update is kept until the new one has run for a while.
    pub(crate) fn forget_previous_version(&self) {
        if is_bundled() {
            on_main_after(Duration::from_secs(20), || {
                std::thread::spawn(|| minimalad_updater::discard_backup(&bundle()));
            });
        }
    }
}
