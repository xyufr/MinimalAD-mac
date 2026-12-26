//! Facts about processes from libproc.
use std::{collections::HashSet, ffi::c_int, mem::size_of};

#[derive(Clone, Copy, Debug, Default)]
pub struct Usage {
    /// CPU time in nanoseconds.
    pub cpu_ns: u64,
    pub footprint: u64,
    pub resident: u64,
    pub peak_footprint: u64,
    pub disk_read: u64,
    pub disk_written: u64,
}

/// Mach time units to nanoseconds; 125/3 on Apple silicon, 1/1 on Intel.
fn to_ns(ticks: u64) -> u64 {
    static BASE: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();
    #[allow(deprecated)] // the crate it points to would be one more dependency for a single call
    let (n, d) = *BASE.get_or_init(|| {
        let mut info = libc::mach_timebase_info { numer: 0, denom: 0 };
        // SAFETY: `info` is a valid place for the result.
        unsafe { libc::mach_timebase_info(&mut info) };
        (u64::from(info.numer.max(1)), u64::from(info.denom.max(1)))
    });
    (u128::from(ticks) * u128::from(n) / u128::from(d)) as u64
}

/// `None` when the process is gone or belongs to someone else.
pub fn usage(pid: i32) -> Option<Usage> {
    // SAFETY: rusage_info_v4 is plain data, and the flavor tells the kernel to fill exactly this type.
    let info = unsafe {
        let mut info: libc::rusage_info_v4 = std::mem::zeroed();
        if libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V4, (&raw mut info).cast()) != 0 {
            return None;
        }
        info
    };
    Some(Usage {
        cpu_ns: to_ns(info.ri_user_time + info.ri_system_time),
        footprint: info.ri_phys_footprint,
        resident: info.ri_resident_size,
        peak_footprint: info.ri_lifetime_max_phys_footprint,
        disk_read: info.ri_diskio_bytesread,
        disk_written: info.ri_diskio_byteswritten,
    })
}

/// Fills `out` with the ids of all processes, reusing its memory.
pub fn all_pids(out: &mut Vec<i32>) {
    // SAFETY: the first call only asks for the count; the second writes at most the given number of bytes.
    unsafe {
        let count = libc::proc_listallpids(std::ptr::null_mut(), 0).max(0) as usize + 64;
        out.resize(count, 0);
        let got = libc::proc_listallpids(out.as_mut_ptr().cast(), (count * size_of::<i32>()) as c_int);
        out.truncate(got.max(0) as usize);
    }
    out.retain(|&p| p > 0);
}

pub fn name(pid: i32) -> String {
    let mut buffer = [0u8; 256];
    // SAFETY: proc_name writes at most the given number of bytes.
    let length = unsafe { libc::proc_name(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    if length <= 0 {
        return format!("pid {pid}");
    }
    String::from_utf8_lossy(&buffer[..length as usize]).into_owned()
}

/// Device and inode of every regular file that a process of this user has open.
pub fn open_files() -> HashSet<(u64, u64)> {
    let mut pids = Vec::new();
    all_pids(&mut pids);
    let mut out = HashSet::new();
    let mut fds: Vec<libc::proc_fdinfo> = Vec::new();
    for pid in pids {
        // SAFETY: sizes passed to libproc are those of the buffers; both structs are plain data.
        unsafe {
            let size = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0);
            if size <= 0 {
                continue;
            }
            let count = size as usize / size_of::<libc::proc_fdinfo>() + 16;
            fds.clear();
            fds.reserve(count);
            let bytes = (count * size_of::<libc::proc_fdinfo>()) as c_int;
            let got = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr().cast(), bytes);
            fds.set_len(got.max(0) as usize / size_of::<libc::proc_fdinfo>());
            for fd in fds.iter().filter(|f| f.proc_fdtype == libc::PROX_FDTYPE_VNODE as u32) {
                let mut info: VnodeFdInfo = std::mem::zeroed();
                let size = size_of::<VnodeFdInfo>() as c_int;
                let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, (&raw mut info).cast(), size);
                if got == size {
                    out.insert((u64::from(info.vnode.vi_stat.vst_dev), info.vnode.vi_stat.vst_ino));
                }
            }
        }
    }
    out
}

const PROC_PIDFDVNODEINFO: c_int = 1;

/// `struct vnode_fdinfo` of <sys/proc_info.h>.
#[repr(C)]
struct VnodeFdInfo {
    file: [u8; 24],
    vnode: libc::vnode_info,
}

extern "C" {
    fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buffer: *mut std::ffi::c_void, size: c_int) -> c_int;
}

/// This process, for the performance panel.
pub fn own_usage() -> minimalad_monitor::diagnostics::ProcessUsage {
    let pid = std::process::id() as i32;
    let u = usage(pid).unwrap_or_default();
    // SAFETY: proc_taskinfo is plain data, and the kernel writes at most the given size.
    let threads = unsafe {
        let mut info: libc::proc_taskinfo = std::mem::zeroed();
        let size = size_of::<libc::proc_taskinfo>() as c_int;
        libc::proc_pidinfo(pid, libc::PROC_PIDTASKINFO, 0, (&raw mut info).cast(), size);
        info.pti_threadnum.max(0) as u32
    };
    minimalad_monitor::diagnostics::ProcessUsage {
        cpu_seconds: u.cpu_ns as f64 / 1e9,
        resident: u.resident,
        footprint: u.footprint,
        peak_footprint: u.peak_footprint,
        threads,
        disk_read: u.disk_read,
        disk_written: u.disk_written,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn sees_itself() {
        let me = std::process::id() as i32;
        let u = usage(me).unwrap();
        assert!(u.footprint > 100_000 && u.resident > 100_000 && u.cpu_ns > 0);
        let mut pids = Vec::new();
        all_pids(&mut pids);
        assert!(pids.contains(&me) && pids.len() > 20);
        assert!(usage(-5).is_none());
        assert_eq!(name(-5), "pid -5");
    }

    #[test]
    fn open_files_include_ours_only_while_open() {
        let path = std::env::temp_dir().join(format!("minimalad-test-open-{}", std::process::id()));
        let file = std::fs::File::create(&path).unwrap();
        let meta = file.metadata().unwrap();
        let id = (meta.dev(), meta.ino());
        assert!(open_files().contains(&id));
        drop(file);
        assert!(!open_files().contains(&id));
    }
}
