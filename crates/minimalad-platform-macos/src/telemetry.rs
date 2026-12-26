//! Samples CPU, memory, GPU, disk, network and processes. No helper programs, no administrator rights.
//! Buffers and IOKit handles are kept between samples, so a sample allocates next to nothing.
use crate::process;
use minimalad_monitor::{is_dev_tool, GpuSample, ProcessEntry, Snapshot};
use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_io_kit::{
    io_object_t, kIOMainPortDefault, IOIteratorNext, IOObjectRelease, IORegistryEntryCreateCFProperty,
    IOServiceGetMatchingServices, IOServiceMatching,
};
use std::{
    collections::HashMap,
    ffi::CStr,
    mem::size_of,
    time::{Duration, Instant, SystemTime},
};

/// What a sample should include. Everything that no view shows is skipped.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Wanted {
    pub per_core: bool,
    pub gpu: bool,
    pub disk: bool,
    pub network: bool,
    pub processes: bool,
}

/// IOKit services of one class. Looked up again now and then, because disks come and go.
struct Services {
    class: &'static CStr,
    list: Vec<io_object_t>,
    found: Option<Instant>,
}

impl Services {
    fn new(class: &'static CStr) -> Self {
        Self { class, list: Vec::new(), found: None }
    }

    fn get(&mut self) -> &[io_object_t] {
        if self.found.is_none_or(|t| t.elapsed() > Duration::from_secs(30)) {
            self.release();
            self.found = Some(Instant::now());
            let mut iterator = 0;
            // SAFETY: the class name is a C string and `iterator` a valid place for the result. The matching
            // dictionary is consumed by the call, which its owned argument expresses.
            let result = unsafe {
                let Some(matching) = IOServiceMatching(self.class.as_ptr()) else { return &[] };
                let matching = CFRetained::cast_unchecked::<CFDictionary>(matching);
                IOServiceGetMatchingServices(kIOMainPortDefault, Some(matching), &mut iterator)
            };
            if result == 0 {
                self.list.extend(std::iter::from_fn(|| Some(IOIteratorNext(iterator)).filter(|&s| s != 0)));
                IOObjectRelease(iterator);
            }
        }
        &self.list
    }

    fn release(&mut self) {
        for service in self.list.drain(..) {
            IOObjectRelease(service);
        }
    }
}

impl Drop for Services {
    fn drop(&mut self) {
        self.release();
    }
}

fn property(service: io_object_t, key: &CFString) -> Option<CFRetained<CFType>> {
    // SAFETY: `service` is a live handle owned by `Services`; a stale one only makes the call return nothing.
    unsafe { IORegistryEntryCreateCFProperty(service, Some(key), None, 0) }
}

fn number(dict: &CFDictionary, key: &CFString) -> Option<f64> {
    // SAFETY: property dictionaries of IOKit have string keys and Core Foundation values, and the dictionary
    // keeps the value alive while it is read here.
    unsafe {
        let value = dict.value((key as *const CFString).cast()).cast::<CFType>().as_ref()?;
        value.downcast_ref::<CFNumber>()?.as_f64()
    }
}

/// Turns growing totals into a rate per second.
#[derive(Default)]
struct Rate(Option<(Instant, [u64; 2])>);

impl Rate {
    fn update(&mut self, now: Instant, totals: [u64; 2]) -> (f64, f64) {
        let Some((then, before)) = self.0.replace((now, totals)) else { return (0.0, 0.0) };
        let seconds = now.duration_since(then).as_secs_f64();
        if seconds < 0.05 {
            return (0.0, 0.0);
        }
        // Totals shrink when a disk or an interface goes away.
        let rate = |i: usize| totals[i].saturating_sub(before[i]) as f64 / seconds;
        (rate(0), rate(1))
    }
}

struct Keys {
    performance: CFRetained<CFString>,
    model: CFRetained<CFString>,
    utilization: [CFRetained<CFString>; 3],
    used: [CFRetained<CFString>; 2],
    allocated: CFRetained<CFString>,
    vram_free: CFRetained<CFString>,
    statistics: CFRetained<CFString>,
    read: CFRetained<CFString>,
    written: CFRetained<CFString>,
}

pub struct Collector {
    pub cpu_brand: String,
    pub cores: usize,
    ram_total: u64,
    cpu_mhz: Option<f64>,
    host: libc::mach_port_t,
    page: f64,
    ticks: Vec<[u32; 4]>,
    accelerators: Services,
    gpu_name: Option<String>,
    drives: Services,
    disk: Rate,
    interfaces: Vec<u64>,
    network: Rate,
    own: Option<(Instant, u64)>,
    pids: Vec<i32>,
    processes: HashMap<i32, (Instant, process::Usage)>,
    keys: Keys,
}

// SAFETY: IOKit and Mach handles are process-wide, and the constant strings are immutable. `&mut self` keeps two
// threads from sampling at the same time.
unsafe impl Send for Collector {}

fn sysctl_bytes(name: &CStr) -> Option<Vec<u8>> {
    let mut size = 0;
    // SAFETY: the first call asks for the size, the second writes at most that many bytes.
    unsafe {
        if libc::sysctlbyname(name.as_ptr(), std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 {
            return None;
        }
        let mut data = vec![0u8; size];
        let ok = libc::sysctlbyname(name.as_ptr(), data.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0);
        data.truncate(size);
        (ok == 0 && size > 0).then_some(data)
    }
}

fn sysctl_u64(name: &CStr) -> Option<u64> {
    let data = sysctl_bytes(name)?;
    match data.len() {
        4 => Some(u64::from(u32::from_ne_bytes(data.try_into().ok()?))),
        _ => Some(u64::from_ne_bytes(data.try_into().ok()?)),
    }
}

impl Default for Collector {
    fn default() -> Self {
        Self::new()
    }
}

impl Collector {
    #[allow(deprecated)] // libc points to another crate for mach_host_self; the function itself is current.
    pub fn new() -> Self {
        let text = |d: Vec<u8>| String::from_utf8_lossy(d.split(|&b| b == 0).next().unwrap_or(&[])).into_owned();
        // SAFETY: these calls have no preconditions. The host port is asked for once, because every call adds a
        // reference to it.
        let (host, page) = unsafe { (libc::mach_host_self(), libc::sysconf(libc::_SC_PAGESIZE)) };
        let s = CFString::from_static_str;
        Self {
            cpu_brand: sysctl_bytes(c"machdep.cpu.brand_string").map_or_else(|| "Apple Silicon".into(), text),
            cores: std::thread::available_parallelism().map_or(1, usize::from),
            ram_total: sysctl_u64(c"hw.memsize").unwrap_or(0),
            cpu_mhz: sysctl_u64(c"hw.cpufrequency").filter(|&f| f > 0).map(|f| f as f64 / 1e6),
            host,
            page: page as f64,
            ticks: Vec::new(),
            accelerators: Services::new(c"IOAccelerator"),
            gpu_name: None,
            drives: Services::new(c"IOBlockStorageDriver"),
            disk: Rate::default(),
            interfaces: Vec::new(),
            network: Rate::default(),
            own: None,
            pids: Vec::new(),
            processes: HashMap::new(),
            keys: Keys {
                performance: s("PerformanceStatistics"),
                model: s("model"),
                utilization: ["Device Utilization %", "GPU Activity(%)", "Renderer Utilization %"].map(s),
                used: ["In use system memory", "vramUsedBytes"].map(s),
                allocated: s("Alloc system memory"),
                vram_free: s("vramFreeBytes"),
                statistics: s("Statistics"),
                read: s("Bytes (Read)"),
                written: s("Bytes (Write)"),
            },
        }
    }

    pub fn sample(&mut self, want: Wanted) -> Snapshot {
        let now = Instant::now();
        let mut s = Snapshot {
            timestamp: SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64()),
            cpu_mhz: self.cpu_mhz,
            ..Default::default()
        };
        self.cpu(want.per_core, &mut s);
        self.memory(&mut s);
        if want.gpu {
            s.gpu = self.gpu();
        }
        if want.disk {
            let totals = self.disk_totals();
            (s.disk_read_bps, s.disk_write_bps) = self.disk.update(now, totals);
        }
        if want.network {
            let totals = self.network_totals();
            (s.net_down_bps, s.net_up_bps) = self.network.update(now, totals);
        }
        if let Some(usage) = process::usage(std::process::id() as i32) {
            s.app_memory_mb = usage.footprint as f64 / 1_048_576.0;
            if let Some((then, before)) = self.own.replace((now, usage.cpu_ns)) {
                s.app_cpu = self.cpu_share(now, then, usage.cpu_ns, before);
            }
        }
        if want.processes {
            self.rank_processes(now, &mut s);
        } else if !self.processes.is_empty() {
            self.processes = HashMap::new();
            self.pids = Vec::new();
        }
        s
    }

    /// Percent of the whole machine.
    fn cpu_share(&self, now: Instant, then: Instant, ns: u64, before: u64) -> f64 {
        let elapsed = now.duration_since(then).as_nanos() as f64 * self.cores as f64;
        if elapsed < 5e7 {
            return 0.0;
        }
        (ns.saturating_sub(before) as f64 / elapsed * 100.0).min(100.0)
    }

    #[allow(deprecated)] // mach_task_self, as above
    fn cpu(&mut self, per_core: bool, s: &mut Snapshot) {
        let (mut count, mut info, mut length) = (0, std::ptr::null_mut(), 0);
        // SAFETY: on success the kernel hands over an array of `length` integers in memory that belongs to us and
        // is given back below, after the copy.
        let current: Vec<[u32; 4]> = unsafe {
            let flavor = libc::PROCESSOR_CPU_LOAD_INFO;
            if libc::host_processor_info(self.host, flavor, &mut count, &mut info, &mut length) != 0 {
                return;
            }
            let all = std::slice::from_raw_parts(info.cast::<u32>(), length as usize);
            let copy = all.as_chunks::<4>().0.to_vec();
            libc::vm_deallocate(libc::mach_task_self(), info as usize, length as usize * size_of::<i32>());
            copy
        };
        // Order of the states: user, system, idle, nice.
        let (mut busy, mut all) = (0u64, 0u64);
        if self.ticks.len() == current.len() {
            for (new, old) in current.iter().zip(&self.ticks) {
                let delta = |i: usize| u64::from(new[i].wrapping_sub(old[i]));
                let active = delta(0) + delta(1) + delta(3);
                let total = active + delta(2);
                if per_core {
                    s.per_core.push(active as f32 / total.max(1) as f32 * 100.0);
                }
                busy += active;
                all += total;
            }
        } else if per_core {
            s.per_core = vec![0.0; current.len()];
        }
        s.cpu = busy as f64 / all.max(1) as f64 * 100.0;
        self.ticks = current;
    }

    /// The same definition of used memory as Activity Monitor: app, wired and compressed.
    fn memory(&self, s: &mut Snapshot) {
        const GB: f64 = 1_073_741_824.0;
        s.ram_total_gb = self.ram_total as f64 / GB;
        // SAFETY: the struct is plain data and `count` tells the kernel its size.
        let vm = unsafe {
            let mut vm: libc::vm_statistics64 = std::mem::zeroed();
            let mut count = libc::HOST_VM_INFO64_COUNT;
            if libc::host_statistics64(self.host, libc::HOST_VM_INFO64, (&raw mut vm).cast(), &mut count) != 0 {
                return;
            }
            vm
        };
        let app = vm.internal_page_count.checked_sub(vm.purgeable_count).unwrap_or(vm.active_count);
        let pages = f64::from(app) + f64::from(vm.wire_count) + f64::from(vm.compressor_page_count);
        let used = (pages * self.page).min(self.ram_total as f64);
        s.ram_used_gb = used / GB;
        s.ram = used / (self.ram_total as f64).max(1.0) * 100.0;
    }

    fn gpu(&mut self) -> GpuSample {
        const MB: f64 = 1_048_576.0;
        let keys = &self.keys;
        let mut out = GpuSample::default();
        for &service in self.accelerators.get() {
            if self.gpu_name.is_none() {
                self.gpu_name = property(service, &keys.model).and_then(|v| {
                    let text = v.downcast_ref::<CFString>().map(ToString::to_string);
                    text.filter(|t| !t.is_empty())
                });
            }
            let Some(stats) = property(service, &keys.performance) else { continue };
            let Some(stats) = stats.downcast_ref::<CFDictionary>() else { continue };
            if let Some(busy) = keys.utilization.iter().find_map(|k| number(stats, k)) {
                out.percent = Some(out.percent.unwrap_or(0.0).max(busy.clamp(0.0, 100.0)));
            }
            if let Some(used) = keys.used.iter().find_map(|k| number(stats, k)) {
                out.used_mb = Some(used / MB);
                let free = number(stats, &keys.vram_free).map(|f| used + f);
                out.total_mb = free.or_else(|| number(stats, &keys.allocated)).map(|t| t / MB);
            }
        }
        out.name = self.gpu_name.clone().unwrap_or_else(|| self.cpu_brand.clone());
        out
    }

    fn disk_totals(&mut self) -> [u64; 2] {
        let mut totals = [0u64; 2];
        for &drive in self.drives.get() {
            let Some(stats) = property(drive, &self.keys.statistics) else { continue };
            let Some(stats) = stats.downcast_ref::<CFDictionary>() else { continue };
            totals[0] += number(stats, &self.keys.read).unwrap_or(0.0) as u64;
            totals[1] += number(stats, &self.keys.written).unwrap_or(0.0) as u64;
        }
        totals
    }

    /// Bytes received and sent by Ethernet, Wi-Fi and cellular interfaces, from 64-bit counters.
    fn network_totals(&mut self) -> [u64; 2] {
        const WIFI: u8 = 0x47;
        const ETHERNET: u8 = 0x06;
        const CELLULAR: u8 = 0xFF;
        let mut mib = [libc::CTL_NET, libc::PF_ROUTE, 0, 0, libc::NET_RT_IFLIST2, 0];
        let mut size = self.interfaces.len() * 8;
        loop {
            let buffer = if size == 0 { std::ptr::null_mut() } else { self.interfaces.as_mut_ptr().cast() };
            // SAFETY: `size` is the length of the buffer, or 0 with no buffer to ask how much is needed.
            let ok = unsafe { libc::sysctl(mib.as_mut_ptr(), 6, buffer, &mut size, std::ptr::null_mut(), 0) } == 0;
            if ok && !buffer.is_null() {
                break;
            }
            if !ok && buffer.is_null() {
                return [0; 2];
            }
            // Room for a few interfaces that appear before the next call.
            let needed = if ok { size + 4096 } else { self.interfaces.len() * 16 + 4096 };
            if needed > 1 << 20 {
                return [0; 2];
            }
            self.interfaces.resize(needed.div_ceil(8), 0);
            size = self.interfaces.len() * 8;
        }
        let base = self.interfaces.as_ptr().cast::<u8>();
        let (mut at, mut totals) = (0, [0u64; 2]);
        while at + size_of::<libc::if_msghdr>() <= size {
            // SAFETY: the check above keeps the read inside the `size` bytes that the kernel wrote. Messages are
            // plain data and may be unaligned.
            let head = unsafe { base.add(at).cast::<libc::if_msghdr>().read_unaligned() };
            let length = usize::from(head.ifm_msglen);
            if length == 0 || at + length > size {
                break;
            }
            if i32::from(head.ifm_type) == libc::RTM_IFINFO2 && length >= size_of::<libc::if_msghdr2>() {
                // SAFETY: as above; this message is long enough for the larger type.
                let m = unsafe { base.add(at).cast::<libc::if_msghdr2>().read_unaligned() };
                let up = libc::IFF_UP | libc::IFF_RUNNING;
                let live = m.ifm_flags & up == up && m.ifm_flags & libc::IFF_LOOPBACK == 0;
                if live && [ETHERNET, WIFI, CELLULAR].contains(&m.ifm_data.ifi_type) {
                    totals[0] += m.ifm_data.ifi_ibytes;
                    totals[1] += m.ifm_data.ifi_obytes;
                }
            }
            at += length;
        }
        totals
    }

    fn rank_processes(&mut self, now: Instant, s: &mut Snapshot) {
        process::all_pids(&mut self.pids);
        // Names are only looked up for the few processes that end up in a list.
        let mut rows: Vec<(i32, f64, f64, f64)> = Vec::with_capacity(self.pids.len());
        let mut next = HashMap::with_capacity(self.pids.len());
        for &pid in &self.pids {
            let Some(usage) = process::usage(pid) else { continue };
            let (mut cpu, mut disk) = (0.0, 0.0);
            if let Some((then, before)) = self.processes.get(&pid) {
                let seconds = now.duration_since(*then).as_secs_f64();
                if seconds > 0.05 {
                    cpu = self.cpu_share(now, *then, usage.cpu_ns, before.cpu_ns);
                    let bytes = usage.disk_read.saturating_sub(before.disk_read)
                        + usage.disk_written.saturating_sub(before.disk_written);
                    disk = bytes as f64 / seconds;
                }
            }
            rows.push((pid, cpu, usage.footprint as f64 / 1_048_576.0, disk));
            next.insert(pid, (now, usage));
        }
        self.processes = next;
        let mut names: HashMap<i32, String> = HashMap::new();
        let mut top = |key: fn(&(i32, f64, f64, f64)) -> f64| -> Vec<ProcessEntry> {
            let order = |a: &(i32, f64, f64, f64), b: &(i32, f64, f64, f64)| key(b).total_cmp(&key(a));
            if rows.len() > 10 {
                rows.select_nth_unstable_by(9, order);
            }
            let count = rows.len().min(10);
            rows[..count].sort_by(order);
            rows[..count]
                .iter()
                .map(|&(pid, cpu, memory_mb, disk_bps)| {
                    let name = names.entry(pid).or_insert_with(|| process::name(pid)).clone();
                    ProcessEntry { pid, cpu, memory_mb, disk_bps, dev_tool: is_dev_tool(&name), name }
                })
                .collect()
        };
        s.top_cpu = top(|r| r.1);
        s.top_memory = top(|r| r.2);
        s.top_disk = top(|r| r.3);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plausible_values() {
        let mut c = Collector::new();
        let want = Wanted { per_core: true, gpu: true, disk: true, network: true, processes: true };
        c.sample(want);
        // Keep one core busy, so that this process must show up.
        let until = Instant::now() + Duration::from_millis(600);
        while Instant::now() < until {
            std::hint::spin_loop();
        }
        let s = c.sample(want);
        assert_eq!(s.per_core.len(), c.cores);
        assert!(s.cpu > 1.0 && s.cpu <= 100.0, "{}", s.cpu);
        let one_core = 100.0 / c.cores as f64;
        assert!(s.app_cpu > one_core * 0.7 && s.app_cpu < one_core * 1.5, "{} of {one_core}", s.app_cpu);
        assert!(s.ram > 5.0 && s.ram <= 100.0 && s.ram_total_gb >= 4.0);
        let me = std::process::id() as i32;
        assert!(s.top_cpu.iter().any(|p| p.pid == me && !p.name.is_empty()), "{:?}", s.top_cpu);
        assert!(s.top_memory.windows(2).all(|w| w[0].memory_mb >= w[1].memory_mb));
        assert!(s.disk_read_bps >= 0.0 && s.net_down_bps >= 0.0);
        let s = c.sample(Wanted::default());
        assert!(s.per_core.is_empty() && s.top_cpu.is_empty() && s.gpu.percent.is_none());
    }
}
