//! Text recognition with Apple Vision. Everything happens on this Mac.
use crate::picture::Picture;
use objc2::{rc::Retained, AnyThread};
use objc2_foundation::{NSArray, NSDictionary, NSLocale, NSString};
use objc2_vision::{VNImageRequestHandler, VNRecognizeTextRequest, VNRequest, VNRequestTextRecognitionLevel};
use std::sync::Mutex;

pub const AUTO: &str = "auto";
const PREFERRED: [&str; 10] =
    ["zh-Hans", "zh-Hant", "en-US", "fr-FR", "ja-JP", "ko-KR", "de-DE", "es-ES", "it-IT", "pt-BR"];

struct Request(Retained<VNRecognizeTextRequest>);
// SAFETY: Vision allows a request to be canceled from another thread; nothing else is shared.
unsafe impl Send for Request {}

/// Stops a recognition that is running or about to start.
#[derive(Default)]
pub struct Cancel(Mutex<(bool, Option<Request>)>);

impl Cancel {
    pub fn cancel(&self) {
        let mut state = self.0.lock().unwrap();
        state.0 = true;
        if let Some(Request(r)) = &state.1 {
            // SAFETY: Vision documents that a request may be canceled while it runs.
            unsafe { r.cancel() };
        }
    }
}

fn request() -> Retained<VNRecognizeTextRequest> {
    let request = VNRecognizeTextRequest::new();
    request.setRecognitionLevel(VNRequestTextRecognitionLevel::Accurate);
    request
}

/// Tag and name of each language, the most likely ones first.
pub fn languages() -> Vec<(String, String)> {
    // SAFETY: a query on a valid request.
    let found = unsafe { request().supportedRecognitionLanguagesAndReturnError() };
    let mut tags: Vec<String> = match found {
        Ok(list) => list.iter().map(|t| t.to_string()).collect(),
        Err(_) => PREFERRED[..8].iter().map(|t| (*t).into()).collect(),
    };
    tags.sort_by_key(|t| (PREFERRED.iter().position(|p| p == t).unwrap_or(usize::MAX), t.clone()));
    let locale = NSLocale::currentLocale();
    let name = |tag: &String| locale.localizedStringForLocaleIdentifier(&NSString::from_str(tag)).to_string();
    tags.iter().map(|t| (t.clone(), name(t))).collect()
}

/// Lines of text from top to bottom. Blocks; `None` when it was canceled.
pub fn recognize(picture: &Picture, language: &str, cancel: &Cancel) -> Option<Result<String, String>> {
    let request = request();
    request.setUsesLanguageCorrection(true);
    let auto = language == AUTO;
    request.setAutomaticallyDetectsLanguage(auto);
    let tags = if auto { vec!["zh-Hans", "en-US", "fr-FR", "zh-Hant", "ja-JP"] } else { vec![language] };
    let tags: Vec<_> = tags.into_iter().map(NSString::from_str).collect();
    request.setRecognitionLanguages(&NSArray::from_retained_slice(&tags));
    {
        let mut state = cancel.0.lock().unwrap();
        if state.0 {
            return None;
        }
        state.1 = Some(Request(request.clone()));
    }
    // SAFETY: the image is valid, no options are passed, and the request is of a supported kind.
    let result = unsafe {
        let handler = VNImageRequestHandler::initWithCGImage_options(
            VNImageRequestHandler::alloc(),
            &picture.image(),
            &NSDictionary::new(),
        );
        let list: Retained<NSArray<VNRequest>> =
            NSArray::from_retained_slice(&[Retained::into_super(Retained::into_super(request.clone()))]);
        handler.performRequests_error(&list)
    };
    let mut state = cancel.0.lock().unwrap();
    state.1 = None;
    if state.0 {
        return None;
    }
    Some(match result {
        Err(e) => Err(e.localizedDescription().to_string()),
        Ok(()) => {
            let found = request.results();
            let lines = found.iter().flatten().filter_map(|o| o.topCandidates(1).firstObject());
            let lines: Vec<String> = lines
                .map(|c| minimalad_ocr::clean_line(&c.string().to_string()).trim().to_string())
                .filter(|l| !l.is_empty())
                .collect();
            Ok(lines.join("\n"))
        }
    })
}
