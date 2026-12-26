//! Writes settings for a development run beside an installed copy: other hotkeys, and no update check.
//! `devconfig <folder> [strip|floating|icon]`
use minimalad_config::{AppConfig, ConfigStore, Placement};
use minimalad_core::{hotkey::*, Hotkey};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut config = AppConfig::fresh();
    config.auto_check_updates = false;
    config.performance.placement_mode = match args.get(2).map(String::as_str) {
        Some("floating") => Placement::FloatingDocked,
        Some("icon") => Placement::IconOnly,
        _ => config.performance.placement_mode,
    };
    let mods = CMD | OPTION | CONTROL | SHIFT;
    (config.screenshot_hotkey, config.recording_hotkey) = (Hotkey { key: 122, mods }, Hotkey { key: 120, mods });
    ConfigStore::at(&args[1]).save(&config).unwrap();
    println!("{:?}, every {} ms", config.performance.placement_mode, config.performance.refresh_interval_ms);
}
