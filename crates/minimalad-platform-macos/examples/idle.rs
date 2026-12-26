//! What one sample costs when the Mac is idle and clocks are low: CPU time per part, sampled once per second.
use minimalad_platform_macos::telemetry::{Collector, Wanted};
use std::time::Duration;

fn cpu_us() -> f64 {
    // SAFETY: `t` is a valid place for the result.
    unsafe {
        let mut t: libc::timespec = std::mem::zeroed();
        libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut t);
        t.tv_sec as f64 * 1e6 + t.tv_nsec as f64 / 1e3
    }
}

fn main() {
    let seconds = std::env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(5);
    let none = Wanted { per_core: false, gpu: false, disk: false, network: false, processes: false };
    let kinds = [
        ("cpu, memory, self", none),
        ("and gpu", Wanted { gpu: true, ..none }),
        ("and disk", Wanted { disk: true, ..none }),
        ("and network", Wanted { network: true, ..none }),
        ("and processes", Wanted { processes: true, ..none }),
    ];
    for (name, want) in kinds {
        let mut c = Collector::new();
        c.sample(want);
        let mut times = Vec::new();
        for _ in 0..seconds {
            std::thread::sleep(Duration::from_secs(1));
            let start = cpu_us();
            c.sample(want);
            times.push(cpu_us() - start);
        }
        times.sort_by(f64::total_cmp);
        println!("{name}: median {:.0} µs", times[times.len() / 2]);
    }
}
