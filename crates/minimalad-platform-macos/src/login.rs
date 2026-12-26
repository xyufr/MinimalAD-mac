//! "Launch at Login", through the login items of System Settings.
use objc2_service_management::{SMAppService, SMAppServiceStatus};

pub fn is_enabled() -> bool {
    // SAFETY: plain queries without arguments.
    crate::is_bundled() && unsafe { SMAppService::mainAppService().status() } == SMAppServiceStatus::Enabled
}

pub fn set_enabled(on: bool) -> Result<(), String> {
    if !crate::is_bundled() {
        return Err("MinimalAD.app".into());
    }
    // SAFETY: both only change this app's own login item.
    let result = unsafe {
        let service = SMAppService::mainAppService();
        if on {
            service.registerAndReturnError()
        } else {
            service.unregisterAndReturnError()
        }
    };
    result.map_err(|e| e.localizedDescription().to_string())
}
