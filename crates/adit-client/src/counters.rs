// SPDX-License-Identifier: Apache-2.0
//! H-zero instrumentation (law 1): counters read on the GPU host around a transfer window.
//!
//! - CPU-seconds, whole host (`/proc/stat`) and this process (`/proc/self/stat`).
//! - EFA device counters (`/sys/class/infiniband/*/ports/*/hw_counters/*`): bytes the NIC wrote
//!   into memory, a cross-check of bytes delivered.
//! - Host memory traffic from the integrated memory controllers, via a `perf stat -a` child
//!   spanning exactly the window, when the instance exposes uncore IMC events. When it does not,
//!   the row says `unavailable` rather than a number. P5-class hosts under KVM expose none (#163).
//! - DRAM traffic the CPUs cause, from core-PMU fill events in the same perf child
//!   (`cpu_dram_fill_bytes`, law-1 decision on #163): cache-line fills from DRAM, which catch CPU
//!   copies and bounce buffers. They miss DMA by a NIC or GPU into host memory, and writebacks.
//! - DMA-side evidence: host memory this process pinned (`VmPin`, which RDMA registration of host
//!   pages raises and of GPU memory does not), this process's RDMA memory registrations
//!   (`rdma res show mr`), and the host page-cache delta (`/proc/meminfo`).

use std::collections::BTreeMap;
use std::process::{Child, Command, Stdio};

const CLK_TCK: f64 = 100.0;

/// One read of `/proc/stat`: busy ticks (user nice system irq softirq; `guest*` are already in
/// `user`, `steal` is not this host's work), idle + iowait ticks, online CPUs, and when.
#[derive(Debug, Clone, Copy)]
struct HostStat {
    busy: u64,
    idle: u64,
    cpus: u64,
    at: std::time::Instant,
}

fn host_stat_from(text: &str, at: std::time::Instant) -> Option<HostStat> {
    let line = text.lines().next()?;
    let f: Vec<u64> = line.split_whitespace().skip(1).filter_map(|x| x.parse().ok()).collect();
    let g = |i: usize| f.get(i).copied().unwrap_or(0);
    let cpus =
        text.lines().filter(|l| l.starts_with("cpu") && l.as_bytes().get(3).is_some_and(u8::is_ascii_digit)).count();
    Some(HostStat { busy: g(0) + g(1) + g(2) + g(5) + g(6), idle: g(3) + g(4), cpus: cpus as u64, at })
}

fn host_stat() -> Option<HostStat> {
    let at = std::time::Instant::now();
    host_stat_from(&std::fs::read_to_string("/proc/stat").ok()?, at)
}

/// Host CPU-seconds busy between two reads, two ways (#27).
/// - `precise`: online CPUs × wall − (idle + iowait). Under NOHZ the kernel accounts idle precisely,
///   so this counts short bursts that run between ticks.
/// - `ticks`: the tick-sampled user/system/irq sum. On a mostly idle many-core host, work that wakes
///   every ~100 µs (NIXL progress threads, notification pumps) is largely missed by ticks: G2 on
///   p5en read host 1.49 s against 3.60 s for the process alone.
fn host_busy(a: &HostStat, b: &HostStat) -> (f64, f64) {
    let wall = b.at.duration_since(a.at).as_secs_f64();
    let idle = b.idle.saturating_sub(a.idle) as f64 / CLK_TCK;
    let precise = (b.cpus.min(a.cpus) as f64 * wall - idle).max(0.0);
    (precise, b.busy.saturating_sub(a.busy) as f64 / CLK_TCK)
}

fn proc_cpu_jiffies() -> Option<u64> {
    let s = std::fs::read_to_string("/proc/self/stat").ok()?;
    let rest = &s[s.rfind(')')? + 2..];
    let f: Vec<&str> = rest.split(' ').collect();
    Some(f.get(11)?.parse::<u64>().ok()? + f.get(12)?.parse::<u64>().ok()?)
}

/// Counters per EFA device (`rdmap…`), summed over its ports.
type DevCounters = BTreeMap<String, BTreeMap<String, u64>>;

fn efa_counters() -> DevCounters {
    let mut out = DevCounters::new();
    let Ok(devs) = std::fs::read_dir("/sys/class/infiniband") else { return out };
    for dev in devs.flatten() {
        let Ok(ports) = std::fs::read_dir(dev.path().join("ports")) else { continue };
        let per = out.entry(dev.file_name().to_string_lossy().into_owned()).or_default();
        for port in ports.flatten() {
            let Ok(ctrs) = std::fs::read_dir(port.path().join("hw_counters")) else { continue };
            for c in ctrs.flatten() {
                if let Ok(v) = std::fs::read_to_string(c.path()).map(|s| s.trim().parse::<u64>()) {
                    let name = c.file_name().to_string_lossy().into_owned();
                    *per.entry(name).or_default() += v.unwrap_or(0);
                }
            }
        }
    }
    out
}

/// Per-device deltas `after - before`.
fn delta(before: &DevCounters, after: &DevCounters) -> DevCounters {
    after
        .iter()
        .map(|(dev, ctrs)| {
            let b = before.get(dev);
            let d = ctrs
                .iter()
                .map(|(k, v)| (k.clone(), v.saturating_sub(b.and_then(|b| b.get(k)).copied().unwrap_or(0))))
                .collect();
            (dev.clone(), d)
        })
        .collect()
}

/// Core-PMU fill events per CPU vendor, from `hack/perfprobe.sh` on the client AMI (#163,
/// 2026-12-20). Over 16 GiB written to and read back from tmpfs, against a ~0.1 GB null, they counted:
/// - AMD EPYC 7R13 (c6a.48xlarge, as p5e): 1.06x and 1.14x of the bytes moved;
/// - Intel Xeon 8488C (c7i.48xlarge, as p5en): 1.04x and 1.02x.
///
/// Intel's offcore-response events do not open in a KVM guest. Each count is one 64-byte line.
pub fn fill_events_for(vendor: &str) -> &'static str {
    match vendor {
        "AuthenticAMD" => "ls_any_fills_from_sys.mem_io_local,ls_any_fills_from_sys.mem_io_remote,l2_pf_miss_l2_l3",
        "GenuineIntel" => "longest_lat_cache.miss",
        _ => "",
    }
}

/// `auto` resolves to this host's vendor's fill events (empty if unknown); anything else is used
/// as given (empty disables).
pub fn resolve_fill_events(spec: &str) -> String {
    if spec != "auto" {
        return spec.to_string();
    }
    let vendor = std::fs::read_to_string("/proc/cpuinfo")
        .ok()
        .and_then(|t| {
            t.lines().find_map(|l| {
                l.strip_prefix("vendor_id").map(|v| v.trim_start_matches([' ', '\t', ':']).trim().to_string())
            })
        })
        .unwrap_or_default();
    fill_events_for(&vendor).to_string()
}

/// `Cached` + `Buffers` from `/proc/meminfo`, in bytes.
fn page_cache_bytes() -> Option<u64> {
    let t = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb = |k: &str| t.lines().find_map(|l| l.strip_prefix(k)?.split_whitespace().next()?.parse::<u64>().ok());
    Some((kb("Cached:")? + kb("Buffers:")?) * 1024)
}

/// This process's pinned memory (`VmPin`, kB): RDMA registration of host pages pins them and raises
/// it; registration of GPU memory (dmabuf) does not.
fn vm_pinned_kb() -> Option<u64> {
    let t = std::fs::read_to_string("/proc/self/status").ok()?;
    t.lines().find_map(|l| l.strip_prefix("VmPin:")?.split_whitespace().next()?.parse().ok())
}

/// This process's RDMA memory registrations (count, total bytes), from `rdma -j res show mr`.
fn own_mrs() -> Option<(usize, u64)> {
    let out = Command::new("rdma").args(["-j", "res", "show", "mr"]).stderr(Stdio::null()).output().ok()?;
    own_mrs_from(&String::from_utf8_lossy(&out.stdout), std::process::id())
}

fn own_mrs_from(json: &str, pid: u32) -> Option<(usize, u64)> {
    let v: serde_json::Value = serde_json::from_str(json.trim()).ok()?;
    let mine: Vec<u64> = v
        .as_array()?
        .iter()
        .filter(|m| m.get("pid").and_then(|p| p.as_u64()) == Some(pid as u64))
        .filter_map(|m| m.get("mrlen").and_then(|l| l.as_u64()))
        .collect();
    Some((mine.len(), mine.iter().sum()))
}

pub struct Window {
    host0: Option<HostStat>,
    proc0: Option<u64>,
    efa0: DevCounters,
    perf: Option<(Child, std::path::PathBuf)>,
    /// Event names counted as fills (`cpu_dram_fill_bytes`) rather than IMC reads/writes.
    fill: Vec<String>,
    cache0: Option<u64>,
    t0: std::time::Instant,
}

#[derive(Debug, Clone, Default)]
pub struct Measured {
    /// Host CPU-seconds busy, precise (online CPUs × wall − idle − iowait; #27).
    pub host_cpu_s: Option<f64>,
    /// The tick-sampled host busy figure, kept as a cross-check: it undercounts bursty work.
    pub host_cpu_ticks_s: Option<f64>,
    pub proc_cpu_s: Option<f64>,
    /// Bytes the EFA device(s) received by RDMA write, if the counter exists.
    pub efa_rx_bytes: Option<u64>,
    /// Bytes the NIC itself placed into registered memory by one-sided RDMA (write receive plus
    /// read), if the device exposes those counters. Compared with the payload, this is the per-row
    /// evidence that no host copy happened (#26): an EFA that emulates RDMA moves the same bytes
    /// as two-sided receives and leaves these at zero.
    pub nic_placed_bytes: Option<u64>,
    /// Counter deltas summed over every EFA device.
    pub efa: BTreeMap<String, u64>,
    /// Counter deltas per EFA device: which rails carried the transfer (G2, multi-card hosts).
    pub efa_by_dev: DevCounters,
    pub mem_read_bytes: Option<u64>,
    pub mem_write_bytes: Option<u64>,
    /// DRAM cache-line fills caused by this host's CPUs, in bytes (fill events × 64), if counted.
    pub cpu_dram_fill_bytes: Option<u64>,
    /// The window's wall time, for subtracting a null fill rate.
    pub wall_s: f64,
    /// Host page cache (`Cached` + `Buffers`) after minus before, in bytes.
    pub page_cache_delta_bytes: Option<i64>,
    /// This process's `VmPin` at the end of the window, in kB.
    pub vm_pinned_kb: Option<u64>,
    /// This process's RDMA memory registrations at the end of the window: count and total bytes.
    pub mrs: Option<(usize, u64)>,
    pub perf_note: String,
}

/// IMC CAS events count 64-byte lines.
const CAS_BYTES: u64 = 64;

impl Window {
    /// Start a window. `perf_events` is a comma-separated perf event list counting memory
    /// controller reads and writes (e.g. `uncore_imc/cas_count_read/,uncore_imc/cas_count_write/`);
    /// empty disables perf.
    pub fn start(perf_events: &str) -> Self {
        Self::start_with(perf_events, "")
    }

    /// Start a window counting IMC events `mem_events` (classed read/write by name) and core-PMU
    /// fill events `fill_events` (see [`fill_events_for`]), both comma-separated, in one perf child.
    pub fn start_with(mem_events: &str, fill_events: &str) -> Self {
        let fill: Vec<String> =
            fill_events.split(',').map(str::trim).filter(|e| !e.is_empty()).map(String::from).collect();
        let all: Vec<&str> = mem_events
            .split(',')
            .map(str::trim)
            .filter(|e| !e.is_empty())
            .chain(fill.iter().map(String::as_str))
            .collect();
        let events = all.join(",");
        let perf = (!events.is_empty())
            .then(|| {
                let out = std::env::temp_dir().join(format!("adit-perf-{}.csv", std::process::id()));
                Command::new("perf")
                    .args(["stat", "-a", "-x", ",", "-e", &events, "-o"])
                    .arg(&out)
                    .args(["--", "sleep", "86400"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .ok()
                    .map(|c| (c, out))
            })
            .flatten();
        // Give perf a moment to attach before the window opens.
        if perf.is_some() {
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        Self {
            host0: host_stat(),
            proc0: proc_cpu_jiffies(),
            efa0: efa_counters(),
            perf,
            fill,
            cache0: page_cache_bytes(),
            t0: std::time::Instant::now(),
        }
    }

    pub fn stop(self) -> Measured {
        // Close the process window before the host window (start opened host first), so the host
        // window encloses the process window and host CPU cannot read below process CPU (#27).
        let proc1 = proc_cpu_jiffies();
        let host1 = host_stat();
        let busy = host1.zip(self.host0).map(|(b, a)| host_busy(&a, &b));
        let mut m = Measured {
            host_cpu_s: busy.map(|b| b.0),
            host_cpu_ticks_s: busy.map(|b| b.1),
            proc_cpu_s: proc1.zip(self.proc0).map(|(b, a)| b.saturating_sub(a) as f64 / CLK_TCK),
            wall_s: self.t0.elapsed().as_secs_f64(),
            page_cache_delta_bytes: page_cache_bytes().zip(self.cache0).map(|(b, a)| b as i64 - a as i64),
            vm_pinned_kb: vm_pinned_kb(),
            mrs: own_mrs(),
            ..Default::default()
        };
        m.efa_by_dev = delta(&self.efa0, &efa_counters());
        for ctrs in m.efa_by_dev.values() {
            for (k, v) in ctrs {
                *m.efa.entry(k.clone()).or_default() += v;
            }
        }
        m.efa_rx_bytes = m.efa.get("rdma_write_recv_bytes").or_else(|| m.efa.get("rx_bytes")).copied();
        let (w, r) = (m.efa.get("rdma_write_recv_bytes").copied(), m.efa.get("rdma_read_bytes").copied());
        m.nic_placed_bytes = if w.is_none() && r.is_none() { None } else { Some(w.unwrap_or(0) + r.unwrap_or(0)) };
        match self.perf {
            None => m.perf_note = "perf disabled".into(),
            Some((mut child, path)) => {
                let _ = Command::new("kill").args(["-INT", &child.id().to_string()]).status();
                let _ = child.wait();
                let text = std::fs::read_to_string(&path).unwrap_or_default();
                let _ = std::fs::remove_file(&path);
                let c = classify(&text, &self.fill);
                m.mem_read_bytes = c.mem.map(|x| x.0);
                m.mem_write_bytes = c.mem.map(|x| x.1);
                m.cpu_dram_fill_bytes = c.fill;
                m.perf_note = c.note;
            }
        }
        m
    }
}

/// What one perf CSV says: IMC (read, write) bytes if any IMC event counted, fill bytes if any fill
/// event counted, and a note on events that did not count.
#[derive(Debug, Default, PartialEq)]
struct Classified {
    mem: Option<(u64, u64)>,
    fill: Option<u64>,
    note: String,
}

fn classify(text: &str, fill: &[String]) -> Classified {
    let mut c = Classified::default();
    let (mut rd, mut wr, mut mem_seen, mut fill_bad) = (0u64, 0u64, false, false);
    for line in text.lines().filter(|l| !l.starts_with('#') && !l.is_empty()) {
        let f: Vec<&str> = line.split(',').collect();
        let (Some(v), Some(ev)) = (f.first(), f.get(2)) else { continue };
        let Ok(v) = v.parse::<f64>() else {
            // A fill set missing one of its events would undercount: report none of it.
            fill_bad |= fill.iter().any(|e| e == ev);
            c.note = format!("perf: {ev} {v}");
            continue;
        };
        let bytes = v as u64 * CAS_BYTES;
        if fill.iter().any(|e| e == ev) {
            *c.fill.get_or_insert(0) += bytes;
            continue;
        }
        mem_seen = true;
        if ev.contains("read") {
            rd += bytes;
        } else if ev.contains("write") {
            wr += bytes;
        }
    }
    if mem_seen {
        c.mem = Some((rd, wr));
    }
    if fill_bad {
        c.fill = None;
    }
    if c.mem.is_none() && c.fill.is_none() && c.note.is_empty() {
        c.note = "perf: no counts (events unsupported on this instance?)".into();
    }
    c
}

/// Fill bytes per second with nothing transferring: a window of `secs` over a sleep. Subtracted
/// from each run's fills, scaled by its wall time (law 7: the null run).
pub fn fill_null_rate(fill_events: &str, secs: f64) -> Option<f64> {
    if fill_events.is_empty() || secs <= 0.0 {
        return None;
    }
    let w = Window::start_with("", fill_events);
    std::thread::sleep(std::time::Duration::from_secs_f64(secs));
    let m = w.stop();
    m.cpu_dram_fill_bytes.map(|b| b as f64 / m.wall_s.max(1e-9))
}

/// Law-1 evidence for the notes column (#163): CPU-caused DRAM fills, with the null rate and the net
/// after subtracting it over `wall_s`, plus the DMA-side evidence. `n/a` where not measured.
#[allow(clippy::too_many_arguments)]
pub fn law1_note(
    fill: Option<u64>,
    wall_s: f64,
    null_bps: Option<f64>,
    page_cache_delta: Option<i64>,
    vm_pinned_kb: Option<u64>,
    mrs: Option<(usize, u64)>,
) -> String {
    let na = || "n/a".to_string();
    let net = fill.zip(null_bps).map(|(f, r)| format!("{:.0}", f as f64 - r * wall_s)).unwrap_or_else(na);
    format!(
        "cpu_dram_fill_bytes={} null_fill_bps={} cpu_dram_fill_net={net} page_cache_delta={} vm_pinned_kb={} mrs={}",
        fill.map_or_else(na, |f| f.to_string()),
        null_bps.map_or_else(na, |r| format!("{r:.0}")),
        page_cache_delta.map_or_else(na, |d| d.to_string()),
        vm_pinned_kb.map_or_else(na, |k| k.to_string()),
        mrs.map_or_else(na, |(n, b)| format!("{n}/{b}")),
    )
}

impl Measured {
    /// Bytes NIC-placed per device (RDMA write receive plus read), every device listed.
    pub fn placed_by_dev(&self) -> BTreeMap<String, u64> {
        self.efa_by_dev
            .iter()
            .map(|(d, c)| {
                (
                    d.clone(),
                    c.get("rdma_write_recv_bytes").copied().unwrap_or(0)
                        + c.get("rdma_read_bytes").copied().unwrap_or(0),
                )
            })
            .collect()
    }
}

/// `active/total` devices with a non-zero count, and the per-device list, e.g.
/// `2/16 rdmap0s1=1234,rdmap1s1=0,…`; for the notes column.
pub fn rails_note(per_dev: &BTreeMap<String, u64>) -> String {
    let active = per_dev.values().filter(|&&v| v > 0).count();
    let list: Vec<String> = per_dev.iter().map(|(d, v)| format!("{d}={v}")).collect();
    format!("{active}/{} {}", per_dev.len(), list.join(","))
}

/// How the payload reached registered memory, from the NIC counters (#26).
pub fn placement(nic_placed: Option<u64>, payload: u64) -> &'static str {
    match nic_placed {
        None => "unknown",
        Some(n) if n >= payload => "nic",
        Some(_) => "emulated",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_busy_counts_idle_precisely_and_skips_guest_and_steal() {
        let t0 = std::time::Instant::now();
        // user nice system idle iowait irq softirq steal guest guest_nice; 4 CPUs.
        let a =
            host_stat_from("cpu 100 0 50 1000 10 5 5 7 30 0\ncpu0 1\ncpu1 1\ncpu2 1\ncpu3 1\nintr 9\n", t0).unwrap();
        assert_eq!((a.busy, a.idle, a.cpus), (160, 1010, 4));
        let t1 = t0 + std::time::Duration::from_secs(2);
        // 2 s × 4 CPUs = 800 ticks; idle+iowait grew by 500, busy ticks by only 60.
        let b = host_stat_from("cpu 140 0 70 1490 20 5 5 9 60 0\ncpu0 1\ncpu1 1\ncpu2 1\ncpu3 1\n", t1).unwrap();
        let (precise, ticks) = host_busy(&a, &b);
        assert!((precise - 3.0).abs() < 1e-9, "{precise}");
        assert!((ticks - 0.6).abs() < 1e-9, "{ticks}");
    }

    #[test]
    fn per_device_deltas_and_rails() {
        let mk = |v: &[(&str, &str, u64)]| {
            let mut m = DevCounters::new();
            for &(d, k, x) in v {
                m.entry(d.into()).or_default().insert(k.into(), x);
            }
            m
        };
        let before = mk(&[("a", "rdma_write_recv_bytes", 10), ("b", "rdma_write_recv_bytes", 5)]);
        let after =
            mk(&[("a", "rdma_write_recv_bytes", 30), ("b", "rdma_write_recv_bytes", 5), ("b", "rdma_read_bytes", 7)]);
        let m = Measured { efa_by_dev: delta(&before, &after), ..Default::default() };
        let placed = m.placed_by_dev();
        assert_eq!(placed["a"], 20);
        assert_eq!(placed["b"], 7);
        assert_eq!(rails_note(&placed), "2/2 a=20,b=7");
    }

    #[test]
    fn perf_csv_is_classed_into_imc_and_fill() {
        let fill = vec!["longest_lat_cache.miss".to_string()];
        // Fill events only: no IMC numbers (the old code reported 0/0 as if measured).
        let only_fill = "# started\n\n1000,,longest_lat_cache.miss,5,100.00,,\n";
        assert_eq!(classify(only_fill, &fill), Classified { mem: None, fill: Some(64_000), note: String::new() });
        let both = "10,,uncore_imc/cas_count_read/,5,100.00,,\n20,,uncore_imc/cas_count_write/,5,100.00,,\n\
                    3,,longest_lat_cache.miss,5,100.00,,\n";
        assert_eq!(classify(both, &fill), Classified { mem: Some((640, 1280)), fill: Some(192), note: String::new() });
        let unsupported = "<not supported>,,uncore_imc/cas_count_read/,0,100.00,,\n";
        let c = classify(unsupported, &fill);
        assert_eq!((c.mem, c.fill), (None, None));
        assert!(c.note.contains("not supported"), "{}", c.note);
        assert!(classify("", &fill).note.contains("no counts"));
        // One event of a fill set not counted: the set's sum would undercount, so none is reported.
        let amd: Vec<String> = fill_events_for("AuthenticAMD").split(',').map(String::from).collect();
        let partial = "5,,ls_any_fills_from_sys.mem_io_local,5,100.00,,\n\
                       <not counted>,,l2_pf_miss_l2_l3,0,0.00,,\n";
        let c = classify(partial, &amd);
        assert_eq!((c.mem, c.fill), (None, None));
        assert!(c.note.contains("not counted"), "{}", c.note);
    }

    #[test]
    fn fill_events_by_vendor() {
        assert!(fill_events_for("AuthenticAMD").starts_with("ls_any_fills_from_sys.mem_io_local"));
        assert_eq!(fill_events_for("GenuineIntel"), "longest_lat_cache.miss");
        assert_eq!(fill_events_for("Other"), "");
        assert_eq!(resolve_fill_events("a,b"), "a,b");
        assert_eq!(resolve_fill_events(""), "");
    }

    #[test]
    fn own_mrs_filters_by_pid() {
        let j = r#"[{"ifname":"rdmap0","mrn":1,"mrlen":4096,"pid":7},{"ifname":"rdmap1","mrlen":85899345920,"pid":7},
                    {"ifname":"rdmap0","mrlen":1024,"pid":8},{"ifname":"rdmap0","mrlen":512}]"#;
        assert_eq!(own_mrs_from(j, 7), Some((2, 4096 + 85_899_345_920)));
        assert_eq!(own_mrs_from(j, 9), Some((0, 0)));
        assert_eq!(own_mrs_from("not json", 7), None);
    }

    #[test]
    fn law1_note_nets_out_the_null_rate() {
        let n = law1_note(Some(10_000), 2.0, Some(1_000.0), Some(-4096), Some(12), Some((3, 99)));
        assert_eq!(
            n,
            "cpu_dram_fill_bytes=10000 null_fill_bps=1000 cpu_dram_fill_net=8000 page_cache_delta=-4096 vm_pinned_kb=12 mrs=3/99"
        );
        let n = law1_note(None, 2.0, None, None, None, None);
        assert_eq!(
            n,
            "cpu_dram_fill_bytes=n/a null_fill_bps=n/a cpu_dram_fill_net=n/a page_cache_delta=n/a vm_pinned_kb=n/a mrs=n/a"
        );
    }

    #[test]
    fn placement_verdicts() {
        assert_eq!(placement(None, 10), "unknown");
        assert_eq!(placement(Some(10), 10), "nic");
        assert_eq!(placement(Some(3), 10), "emulated");
        assert_eq!(placement(Some(0), 10), "emulated");
    }

    /// Host CPU over a window must not read below this process's own CPU (#27). Linux only:
    /// elsewhere both counters are unavailable.
    #[test]
    #[cfg(target_os = "linux")]
    fn host_cpu_encloses_process_cpu() {
        let w = Window::start("");
        let t = std::time::Instant::now();
        let mut x = 0u64;
        while t.elapsed() < std::time::Duration::from_millis(400) {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
        }
        std::hint::black_box(x);
        let m = w.stop();
        let (h, p) = (m.host_cpu_s.unwrap(), m.proc_cpu_s.unwrap());
        assert!(p >= 0.3, "busy loop of 0.4 s measured {p} s of process CPU");
        assert!(h + 0.02 >= p, "host {h} s < process {p} s");
    }

    /// The G2 shape (#27): many threads waking every ~100 µs for a short burst. Tick sampling misses
    /// most of it; the precise host figure must still enclose the process's own CPU (allowing ±10 ms
    /// of idle truncation per CPU at each end).
    #[test]
    #[cfg(target_os = "linux")]
    fn host_cpu_encloses_bursty_process_cpu() {
        let w = Window::start("");
        let hs: Vec<_> = (0..8)
            .map(|_| {
                std::thread::spawn(|| {
                    let t = std::time::Instant::now();
                    let mut x = 0u64;
                    while t.elapsed() < std::time::Duration::from_millis(600) {
                        let b = std::time::Instant::now();
                        while b.elapsed() < std::time::Duration::from_micros(40) {
                            x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
                        }
                        std::thread::sleep(std::time::Duration::from_micros(100));
                    }
                    std::hint::black_box(x);
                })
            })
            .collect();
        hs.into_iter().for_each(|h| h.join().unwrap());
        let m = w.stop();
        let (h, p) = (m.host_cpu_s.unwrap(), m.proc_cpu_s.unwrap());
        let cpus = std::thread::available_parallelism().map_or(1, |n| n.get()) as f64;
        assert!(p > 0.1, "bursty threads measured only {p} s of process CPU");
        assert!(h + 0.02 * cpus.sqrt() + 0.02 >= p, "host {h} s < process {p} s (ticks {:?})", m.host_cpu_ticks_s);
    }
}
