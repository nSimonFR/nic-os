"""Push cold memory of idle units into swap before it turns into a stall.

Proactive reclaim after Meta's TMO / Senpai: every INTERVAL_SEC, for each leaf
service cgroup, write

    memory.current x RATIO x max(0, 1 - psi_some / PSI_THRESHOLD)

to its memory.reclaim, where psi_some is the share of the last interval its
own tasks spent stalled on memory (memory.pressure `some` total). A unit
that is idle has no stall and gives up a little every pass; one that is
faulting its pages back gets nothing until it calms down.

psi-oom stays the last resort. This one stands aside while it may be acting:
global `full` avg10 at or above GLOBAL_FULL_MAX, nix-daemon frozen (psi-oom's
first move), or swap nearly full, and for HOLD_SEC after. A cgroup is left
alone for WARMUP_SEC after it appears (a cold start is loading, not idle);
a restarted unit gets a new cgroup inode, so it counts as new.

One summary line per SUMMARY_SEC, never one per write.
"""

import argparse
import ctypes
import errno
import fnmatch
import os
import re
import signal
import time

from ..logs import logger
from ..secrets import env_int, env_str

TAG = "mem-reclaim"
MIB = 1 << 20

TOTAL_RE = re.compile(r"^some .*total=(\d+)", re.M)
FULL_RE = re.compile(r"^full avg10=([\d.]+)", re.M)
MEMINFO_RE = re.compile(r"^(SwapTotal|SwapFree):\s+(\d+) kB", re.M)

MCL_CURRENT, MCL_FUTURE = 1, 2


def env_float(name, default, env=None):
    try:
        return float(env_str(name, "", env).strip())
    except ValueError:
        return default


class Config:
    roots: tuple = ("/sys/fs/cgroup/system.slice", "/sys/fs/cgroup/user.slice")
    pressure: str = "/proc/pressure/memory"
    meminfo: str = "/proc/meminfo"
    frozen_cgroup: str = "/sys/fs/cgroup/system.slice/nix-daemon.service"
    dry_run: bool = True
    interval_sec: int = 6
    ratio: float = 0.0005
    psi_threshold: float = 0.1  # percent of the interval
    max_step_mib: int = 16
    pass_mib: int = 64
    min_mib: int = 32
    warmup_sec: int = 300
    global_full_max: float = 30.0  # percent, avg10
    swap_free_min_pct: int = 10
    hold_sec: int = 60
    summary_sec: int = 60
    exclude: tuple = ()
    gentle: tuple = ()
    gentle_factor: float = 0.25

    def __init__(self, **kw):
        for k, v in kw.items():
            setattr(self, k, v)

    @classmethod
    def from_env(cls, env=None):
        def f(name, attr):
            return env_float(f"MEM_RECLAIM_{name}", getattr(cls, attr), env)

        def i(name, attr):
            return env_int(f"MEM_RECLAIM_{name}", getattr(cls, attr), env)

        def words(name, default=()):
            raw = env_str(f"MEM_RECLAIM_{name}", "", env).split()
            return tuple(raw) or default

        return cls(
            roots=words("ROOTS", cls.roots),
            pressure=env_str("MEM_RECLAIM_PRESSURE", cls.pressure, env),
            meminfo=env_str("MEM_RECLAIM_MEMINFO", cls.meminfo, env),
            frozen_cgroup=env_str("MEM_RECLAIM_FROZEN_CGROUP", cls.frozen_cgroup, env),
            dry_run=env_str("MEM_RECLAIM_DRY_RUN", "1", env) != "0",
            interval_sec=i("INTERVAL_SEC", "interval_sec"),
            ratio=f("RATIO", "ratio"),
            psi_threshold=f("PSI_THRESHOLD", "psi_threshold"),
            max_step_mib=i("MAX_STEP_MIB", "max_step_mib"),
            pass_mib=i("PASS_MIB", "pass_mib"),
            min_mib=i("MIN_MIB", "min_mib"),
            warmup_sec=i("WARMUP_SEC", "warmup_sec"),
            global_full_max=f("GLOBAL_FULL_MAX", "global_full_max"),
            swap_free_min_pct=i("SWAP_FREE_MIN_PCT", "swap_free_min_pct"),
            hold_sec=i("HOLD_SEC", "hold_sec"),
            summary_sec=i("SUMMARY_SEC", "summary_sec"),
            exclude=words("EXCLUDE"),
            gentle=words("GENTLE"),
            gentle_factor=f("GENTLE_FACTOR", "gentle_factor"),
        )


def some_total(text):
    """Microseconds stalled (`some`) from a memory.pressure file, or None."""
    m = TOTAL_RE.search(text)
    return int(m[1]) if m else None


def full_avg10(text):
    m = FULL_RE.search(text)
    return float(m[1]) if m else None


def swap_free_pct(text):
    """Free swap in percent from /proc/meminfo; 100 without swap."""
    fields = {k: int(v) for k, v in MEMINFO_RE.findall(text)}
    total = fields.get("SwapTotal", 0)
    return 100.0 if total == 0 else 100.0 * fields.get("SwapFree", 0) / total


def leaf_services(roots, scandir=os.scandir):
    """{path: inode} of every *.service cgroup with no *.service below it.

    user@1001.service holds hermes.service and the like: its children are
    the targets, not it. Scopes (logins, transient runs) are skipped.
    """
    found = {}

    def walk(path):
        has_service = False
        try:
            entries = list(scandir(path))
        except OSError:
            return False  # removed mid-scan
        for e in entries:
            try:
                if not e.is_dir(follow_symlinks=False):
                    continue
            except OSError:
                continue
            below = walk(e.path)
            if e.name.endswith(".service"):
                if not below:
                    found[e.path] = e.inode()
                has_service = True
            has_service = has_service or below
        return has_service

    for root in roots:
        walk(root)
    return found


def step_bytes(current, pressure_pct, cfg, gentle=False):
    """Bytes to reclaim from one cgroup this pass (the TMO formula)."""
    if current < cfg.min_mib * MIB or cfg.psi_threshold <= 0:
        return 0
    headroom = max(0.0, 1.0 - pressure_pct / cfg.psi_threshold)
    want = current * cfg.ratio * headroom
    if gentle:
        want *= cfg.gentle_factor
    return int(min(want, cfg.max_step_mib * MIB))


class Seen:
    __slots__ = ("inode", "first", "total", "at")

    def __init__(self, inode, first):
        self.inode, self.first = inode, first
        self.total = self.at = None


class Stats:
    def __init__(self):
        self.bytes = {}  # unit -> bytes asked
        self.partial = 0  # writes the kernel could not fully honour
        self.backed_off = {}  # unit -> highest pressure seen, percent
        self.paused = 0.0
        self.reasons = set()
        self.full = []
        self.ticks = 0


class Reclaimer:
    def __init__(self, cfg, *, read, write, scan, log, clock):
        self.cfg, self.read, self.write = cfg, read, write
        self.scan, self.log, self.clock = scan, log, clock
        self.seen = {}  # path -> Seen
        self.hold_until = float("-inf")
        self.stats = Stats()
        self.window_start = None

    def unit(self, path):
        return os.path.basename(path)

    def matches(self, path, patterns):
        name = self.unit(path)
        return any(fnmatch.fnmatchcase(name, p) for p in patterns)

    def pause_reason(self):
        """Why to stand aside this pass: a list, empty to go ahead."""
        reasons = []
        full = full_avg10(self.read(self.cfg.pressure) or "")
        if full is not None:
            self.stats.full.append(full)
            if full >= self.cfg.global_full_max:
                reasons.append("global full")
        events = self.read(f"{self.cfg.frozen_cgroup}/cgroup.events") or ""
        if re.search(r"^frozen 1$", events, re.M):
            reasons.append("nix-daemon frozen")
        meminfo = self.read(self.cfg.meminfo)
        if meminfo and swap_free_pct(meminfo) < self.cfg.swap_free_min_pct:
            reasons.append("swap nearly full")
        return reasons

    def tick(self):
        now = self.clock()
        if self.window_start is None:
            self.window_start = now
        self.stats.ticks += 1
        reasons = self.pause_reason()
        if reasons:
            self.hold_until = now + self.cfg.hold_sec
            self.stats.reasons.update(reasons)
        paused = now < self.hold_until
        if paused:
            self.stats.paused += self.cfg.interval_sec

        cgroups = self.scan(self.cfg.roots)
        for path in [p for p in self.seen if p not in cgroups]:
            del self.seen[path]
        plan = []
        for path, inode in cgroups.items():
            s = self.seen.get(path)
            if s is None or s.inode != inode:
                s = self.seen[path] = Seen(inode, now)
            total = some_total(self.read(f"{path}/memory.pressure") or "")
            prev_total, prev_at = s.total, s.at
            s.total, s.at = total, now
            if self.matches(path, self.cfg.exclude):
                continue
            if total is None or prev_total is None or now <= prev_at:
                continue
            if now - s.first < self.cfg.warmup_sec:
                continue
            pct = 100.0 * (total - prev_total) / ((now - prev_at) * 1e6)
            try:
                current = int(self.read(f"{path}/memory.current") or "0")
            except ValueError:
                continue
            gentle = self.matches(path, self.cfg.gentle)
            n = step_bytes(current, pct, self.cfg, gentle)
            unit = self.unit(path)
            if n == 0:
                if current >= self.cfg.min_mib * MIB and pct > 0:
                    worst = self.stats.backed_off.get(unit, 0.0)
                    self.stats.backed_off[unit] = max(worst, pct)
                continue
            plan.append((n, path))

        if not paused:
            budget = self.cfg.pass_mib * MIB
            for n, path in sorted(plan, reverse=True):
                n = min(n, budget)
                if n <= 0:
                    break
                budget -= n
                self._reclaim(path, n)

        if now - self.window_start >= self.cfg.summary_sec:
            self.summary(now)

    def _reclaim(self, path, n):
        unit = self.unit(path)
        if not self.cfg.dry_run:
            try:
                self.write(f"{path}/memory.reclaim", str(n))
            except OSError as e:
                if e.errno == errno.EAGAIN:  # reclaimed less than asked
                    self.stats.partial += 1
                elif e.errno in (errno.ENOENT, errno.ENODEV):
                    return  # the unit stopped
                else:
                    self.log(f"{unit}: memory.reclaim failed: {e.strerror}")
                    return
        self.stats.bytes[unit] = self.stats.bytes.get(unit, 0) + n

    def summary(self, now):
        st, verb = self.stats, "would reclaim" if self.cfg.dry_run else "reclaimed"
        total = sum(st.bytes.values())
        top = sorted(st.bytes.items(), key=lambda kv: -kv[1])[:5]
        parts = [
            f"{verb} {total / MIB:.1f} MiB from {len(st.bytes)} cgroups"
            + (
                " (" + ", ".join(f"{u} {b / MIB:.1f}" for u, b in top) + ")"
                if top
                else ""
            )
        ]
        if st.partial:
            parts.append(f"{st.partial} partial")
        if st.backed_off:
            hot = sorted(st.backed_off.items(), key=lambda kv: -kv[1])[:3]
            parts.append(
                f"backed off {len(st.backed_off)} ("
                + ", ".join(f"{u} {p:.1f}%" for u, p in hot)
                + ")"
            )
        if st.paused:
            parts.append(f"paused {st.paused:.0f}s ({'; '.join(sorted(st.reasons))})")
        if st.full:
            parts.append(f"global full avg10 max {max(st.full):.0f}%")
        self.log("; ".join(parts))
        self.stats = Stats()
        self.window_start = now
        return total


def read_file(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return None


def write_file(path, text):
    fd = os.open(path, os.O_WRONLY)
    try:
        os.write(fd, text.encode())
    finally:
        os.close(fd)


def lock_memory(log):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.mlockall(MCL_CURRENT | MCL_FUTURE) != 0:
        log(f"mlockall failed: {os.strerror(ctypes.get_errno())}")


def _exit_on_term(*_):
    raise SystemExit(0)


def main(argv=None, env=None, log=None, sleep=time.sleep):
    ap = argparse.ArgumentParser(prog=TAG)
    ap.add_argument("--dry-run", action="store_true", help="log, never write")
    ap.add_argument("--duration", type=int, default=0, help="stop after N seconds")
    args = ap.parse_args(argv)
    cfg = Config.from_env(env)
    if args.dry_run:
        cfg.dry_run = True
    log = log or logger(TAG)
    if not args.duration:
        lock_memory(log)
    log(
        f"started: ratio={cfg.ratio} psi_threshold={cfg.psi_threshold}% "
        f"interval={cfg.interval_sec}s max_step={cfg.max_step_mib}MiB "
        f"pass={cfg.pass_mib}MiB min={cfg.min_mib}MiB dry_run={cfg.dry_run}"
    )

    def clock():
        return time.clock_gettime(time.CLOCK_BOOTTIME)

    r = Reclaimer(
        cfg, read=read_file, write=write_file, scan=leaf_services, log=log, clock=clock
    )
    signal.signal(signal.SIGTERM, _exit_on_term)
    end = clock() + args.duration if args.duration else float("inf")
    while clock() < end:
        r.tick()
        sleep(cfg.interval_sec)
    if r.stats.ticks:
        r.summary(clock())


if __name__ == "__main__":
    main()
