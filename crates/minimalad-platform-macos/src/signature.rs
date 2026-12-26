//! Checks code signatures with the Security framework.
use minimalad_startup::Signature;
use objc2_core_foundation::{CFArray, CFDictionary, CFRetained, CFString, CFURL};
use std::{
    ffi::c_void,
    path::Path,
    ptr::{null, null_mut, NonNull},
};

type Code = *const c_void;

#[link(name = "Security", kind = "framework")]
extern "C" {
    fn SecStaticCodeCreateWithPath(url: &CFURL, flags: u32, out: *mut Code) -> i32;
    fn SecStaticCodeCheckValidity(code: Code, flags: u32, requirement: *const c_void) -> i32;
    fn SecCodeCopySigningInformation(code: Code, flags: u32, out: *mut *mut CFDictionary) -> i32;
    fn SecCodeCopyDesignatedRequirement(code: Code, flags: u32, out: *mut *const c_void) -> i32;
    fn SecCertificateCopySubjectSummary(certificate: *const c_void) -> *mut CFString;
    static kSecCodeInfoCertificates: &'static CFString;
    static kSecCodeInfoTeamIdentifier: &'static CFString;
    static kSecCodeInfoIdentifier: &'static CFString;
}
extern "C" {
    fn CFRelease(object: *const c_void);
}

const CHECK_ALL_ARCHITECTURES: u32 = 1;
const SIGNING_INFORMATION: u32 = 2;
const UNSIGNED: i32 = -67062;
/// Signature failed, invalid, bad resource, resources not found, static code changed.
const BROKEN: [i32; 5] = [-67061, -67045, -67054, -67056, -67034];

/// Whether a program or app is signed and unchanged, and who signed it.
pub fn inspect(path: &Path) -> (Signature, Option<String>) {
    let Some(url) = CFURL::from_file_path(path) else { return (Signature::Error, None) };
    // SAFETY: every out-pointer is valid. Objects from Create and Copy functions are released once, and values are
    // read from the dictionary while it is alive, with the types that Security documents.
    unsafe {
        let mut code: Code = null();
        if SecStaticCodeCreateWithPath(&url, 0, &mut code) != 0 || code.is_null() {
            return (Signature::Error, None);
        }
        let status = SecStaticCodeCheckValidity(code, CHECK_ALL_ARCHITECTURES, null());
        let mut info: *mut CFDictionary = null_mut();
        SecCodeCopySigningInformation(code, SIGNING_INFORMATION, &mut info);
        let publisher = NonNull::new(info).map(|i| CFRetained::from_raw(i)).and_then(|i| publisher(&i));
        CFRelease(code);
        match status {
            0 => (Signature::Valid, publisher),
            UNSIGNED => (Signature::Unsigned, None),
            s if BROKEN.contains(&s) => (Signature::Invalid, publisher),
            _ => (Signature::Error, publisher),
        }
    }
}

/// Whether `new` is unchanged since it was signed, and signed by the same identity and for the same bundle identifier
/// as `current`. An ad-hoc signature names nobody, so then only the first part can be checked.
pub fn is_successor(new: &Path, current: &Path) -> bool {
    if inspect(new).0 != Signature::Valid {
        return false;
    }
    if inspect(current) == (Signature::Valid, None) {
        return true;
    }
    let (Some(new), Some(current)) = (CFURL::from_file_path(new), CFURL::from_file_path(current)) else {
        return false;
    };
    // SAFETY: every out-pointer is valid, and each object that was created is released once.
    unsafe {
        let (mut ours, mut theirs, mut rule): (Code, Code, _) = (null(), null(), null());
        let mut same = false;
        if SecStaticCodeCreateWithPath(&current, 0, &mut ours) == 0
            && SecCodeCopyDesignatedRequirement(ours, 0, &mut rule) == 0
            && SecStaticCodeCreateWithPath(&new, 0, &mut theirs) == 0
        {
            same = SecStaticCodeCheckValidity(theirs, CHECK_ALL_ARCHITECTURES, rule) == 0;
        }
        for object in [ours, theirs, rule].into_iter().filter(|o| !o.is_null()) {
            CFRelease(object);
        }
        same
    }
}

/// # Safety
/// `info` must come from `SecCodeCopySigningInformation`.
unsafe fn publisher(info: &CFDictionary) -> Option<String> {
    // SAFETY: see `inspect`.
    unsafe {
        let value = |key: &'static CFString| {
            let v = info.value(std::ptr::from_ref(key).cast());
            (!v.is_null()).then_some(v)
        };
        let text = |key| value(key).map(|v| (*v.cast::<CFString>()).to_string()).filter(|s| !s.is_empty());
        let leaf = value(kSecCodeInfoCertificates).and_then(|list| {
            let list = &*list.cast::<CFArray>();
            if list.count() == 0 {
                return None;
            }
            let name = NonNull::new(SecCertificateCopySubjectSummary(list.value_at_index(0)))?;
            Some(CFRetained::from_raw(name).to_string())
        });
        let apple =
            || text(kSecCodeInfoIdentifier).filter(|i| i.starts_with("com.apple.")).map(|_| "Apple Inc.".into());
        leaf.or_else(|| text(kSecCodeInfoTeamIdentifier)).or_else(apple)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tells_signed_from_unsigned() {
        let (state, publisher) = inspect(Path::new("/bin/ls"));
        assert_eq!(state, Signature::Valid);
        assert!(publisher.is_some_and(|p| p.contains("Apple") || p.contains("Software Signing")));
        let script = std::env::temp_dir().join(format!("minimalad-test-unsigned-{}", std::process::id()));
        std::fs::write(&script, "#!/bin/sh\n").unwrap();
        assert_eq!(inspect(&script).0, Signature::Unsigned);
        assert_eq!(inspect(Path::new("/nowhere/tool")).0, Signature::Error);
        assert!(is_successor(Path::new("/bin/ls"), Path::new("/bin/ls")));
        assert!(!is_successor(Path::new("/bin/cat"), Path::new("/bin/ls")), "another identifier");
        assert!(!is_successor(&script, Path::new("/bin/ls")));
    }
}
