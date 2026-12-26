//! Prints a few samples and what each kind costs. `cargo run --release -p minimalad-platform-macos --example telemetry`
use minimalad_platform_macos::telemetry::{Collector, Wanted};
use std::time::{Duration, Instant};

fn main() {
    let mut c = Collector::new();
    let all = Wanted { per_core: true, gpu: true, disk: true, network: true, processes: true };
    c.sample(all);
    std::thread::sleep(Duration::from_secs(1));
    let s = c.sample(all);
    println!("{} ({} cores)", c.cpu_brand, c.cores);
    println!("cpu {:.1}% cores {:.0?}", s.cpu, s.per_core);
    println!("ram {:.1}% {:.2}/{:.0} GB", s.ram, s.ram_used_gb, s.ram_total_gb);
    println!("gpu {:?}", s.gpu);
    println!(
        "disk r {:.0} w {:.0} B/s, net d {:.0} u {:.0} B/s",
        s.disk_read_bps, s.disk_write_bps, s.net_down_bps, s.net_up_bps
    );
    for p in s.top_cpu.iter().take(4).chain(s.top_memory.iter().take(3)) {
        println!(
            "  {:>6} {:<28} {:>5.1}% {:>7.1} MB{}",
            p.pid,
            p.name,
            p.cpu,
            p.memory_mb,
            if p.dev_tool { " [DEV]" } else { "" }
        );
    }
    let none = Wanted::default();
    for (name, want) in [
        ("cpu+ram+self", none),
        ("+per core", Wanted { per_core: true, ..none }),
        ("+gpu", Wanted { gpu: true, ..none }),
        ("+disk", Wanted { disk: true, ..none }),
        ("+network", Wanted { network: true, ..none }),
        ("+processes", Wanted { processes: true, ..none }),
    ] {
        c.sample(want);
        let start = Instant::now();
        (0..200).for_each(|_| drop(c.sample(want)));
        println!("{name:<14} {:>7.1} us per sample", start.elapsed().as_micros() as f64 / 200.0);
    }
}
