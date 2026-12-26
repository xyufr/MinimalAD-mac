//! The only network access of the app: requests to GitHub for updates.
use block2::RcBlock;
use objc2::rc::Retained;
use objc2_foundation::{
    NSData, NSError, NSHTTPURLResponse, NSMutableURLRequest, NSString, NSURLResponse, NSURLSession,
    NSURLSessionConfiguration, NSURLSessionDownloadTask, NSURL,
};
use std::path::PathBuf;

/// Downloads a small file into memory. `done` runs on a background thread.
pub fn get(url: &str, done: impl Fn(Result<Vec<u8>, String>) + Send + Sync + 'static) {
    let Some(url) = NSURL::URLWithString(&NSString::from_str(url)).filter(|_| url.starts_with("https://")) else {
        return done(Err("URL".into()));
    };
    let request = NSMutableURLRequest::requestWithURL(&url);
    request.setTimeoutInterval(20.0);
    let set = |value: &str, name: &str| {
        request.setValue_forHTTPHeaderField(Some(&NSString::from_str(value)), &NSString::from_str(name));
    };
    set("application/vnd.github+json", "Accept");
    set("MinimalAD-mac", "User-Agent");
    let block = RcBlock::new(move |data: *mut NSData, response: *mut NSURLResponse, error: *mut NSError| {
        // SAFETY: the session passes valid objects or null.
        let (data, response, error) = unsafe { (data.as_ref(), response.as_ref(), error.as_ref()) };
        if let Some(e) = error {
            return done(Err(e.localizedDescription().to_string()));
        }
        let status = response.and_then(|r| r.downcast_ref::<NSHTTPURLResponse>()).map_or(0, |r| r.statusCode());
        done(match data {
            Some(d) if status == 200 => Ok(d.to_vec()),
            _ => Err(format!("HTTP {status}")),
        });
    });
    // Without cookies and without a cache on disk.
    let session = NSURLSession::sessionWithConfiguration(&NSURLSessionConfiguration::ephemeralSessionConfiguration());
    // SAFETY: the block has the signature of the completion handler.
    unsafe { session.dataTaskWithRequest_completionHandler(&request, &block) }.resume();
    session.finishTasksAndInvalidate();
}

/// A running download. Dropping it does not stop it.
pub struct Download(Retained<NSURLSessionDownloadTask>);

impl Download {
    pub fn received(&self) -> u64 {
        self.0.countOfBytesReceived().max(0) as u64
    }

    pub fn cancel(&self) {
        self.0.cancel();
    }
}

/// Downloads into the new file `target`. `done` runs on a background thread, also after `cancel`.
pub fn download(
    url: &str,
    target: PathBuf,
    done: impl Fn(Result<(), String>) + Send + Sync + 'static,
) -> Option<Download> {
    let url = NSURL::URLWithString(&NSString::from_str(url)).filter(|_| url.starts_with("https://"))?;
    let request = NSMutableURLRequest::requestWithURL(&url);
    request.setValue_forHTTPHeaderField(Some(&NSString::from_str("MinimalAD-mac")), &NSString::from_str("User-Agent"));
    let block = RcBlock::new(move |file: *mut NSURL, response: *mut NSURLResponse, error: *mut NSError| {
        // SAFETY: the session passes valid objects or null.
        let (file, response, error) = unsafe { (file.as_ref(), response.as_ref(), error.as_ref()) };
        if let Some(e) = error {
            return done(Err(e.localizedDescription().to_string()));
        }
        let status = response.and_then(|r| r.downcast_ref::<NSHTTPURLResponse>()).map_or(0, |r| r.statusCode());
        let file = file.and_then(NSURL::path).filter(|_| status == 200);
        // The system removes its file when this block returns.
        done(match file {
            Some(f) => std::fs::copy(f.to_string(), &target).map(|_| ()).map_err(|e| e.to_string()),
            None => Err(format!("HTTP {status}")),
        });
    });
    let session = NSURLSession::sessionWithConfiguration(&NSURLSessionConfiguration::ephemeralSessionConfiguration());
    // SAFETY: the block has the signature of the completion handler.
    let task = unsafe { session.downloadTaskWithRequest_completionHandler(&request, &block) };
    task.resume();
    session.finishTasksAndInvalidate();
    Some(Download(task))
}
