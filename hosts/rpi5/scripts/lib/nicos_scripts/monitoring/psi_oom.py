"""Act on a sustained memory stall before the 60 s watchdog resets the Pi.

earlyoom reads MemAvailable, which stayed at 27-48% in the hour before the
2026-11-05/06 resets, and MGLRU min_ttl_ms=1000 never fires: the oldest
generation was ~28 s old at load 12. PSI `full` measures the stall itself.
When every runnable task waits on memory for STALL_MS out of WINDOW_MS, this
first freezes nix-daemon if it has a worker (a deploy's substitution: the 26.05
deploy reset the Pi at 16 and at 2 jobs), and thaws it once the trigger stays
quiet (and, after an early freeze, full avg10 stays under FREEZE_FULL). A stall that outlasts the freeze is not the deploy's: it SIGKILLs the
process whose death frees the most RAM: resident anon plus a quarter of its
swap, since zram holds swapped pages at ~5:1 (measured 2026-12-04). Ranking
by anon + swap picked mostly-swapped processes: killing them freed little and
cost a cold start that faulted everything back in.

A process that started after its unit was killed is a respawn: killing it
again frees nothing for long. On 2026-11-12 Sure, Hermes and Home Assistant
were killed 50 times between 10:22 and 10:47, each back within a minute,
until the watchdog reset the Pi. Respawns are skipped while a non-respawn
remains.

Units in PSI_OOM_LAST_RESORT are taken after every other non-respawn: a
SIGKILL mid-turn pauses a Hermes conversation until someone resends
(7 Hermes kills 2026-11-26, each followed by Home Assistant's anyway).

Units in PSI_OOM_SHED are expendable: after the freeze and before any kill,
the largest running one is stopped cleanly (`systemctl stop`, so Restart=
does not bring it back), one per cooldown. They are started again one by one
once the trigger has stayed quiet for PSI_OOM_SHED_RESTORE_SEC. Without them
the largest process was a T3 agent session (adj is ignored above 0): 4
sessions SIGKILLed 2026-11-27 17:46-18:33, then a watchdog reset at 18:51.

A unit shed again within twice that delay of its restore brought the stall
back: its next restore waits twice as long, up to SHED_BACKOFF_MAX times.
On 2026-12-02 immich-server was restored and re-stopped 3-5 minutes later,
over and over. Units in PSI_OOM_SHED_ON_DEMAND (socket-activated) are not
started again at all: their socket starts them when a request comes.

Every SNAPSHOT_SEC (every SNAPSHOT_BUSY_SEC while full avg10 is at least
SNAPSHOT_BUSY_FULL) it logs PSI and the units whose death would free the most
RAM, and each action names them too: the 2026-12-10 09:41 reset left only one
kill line and no trace of what had grown. Lines carry the time they were
written, since journald stamps them on receipt and stalls with everything else
(three kills at the same 05:04:37.9 that morning).

The freeze also comes early: once full avg10 reaches FREEZE_FULL while
nix-daemon has a worker, before any trigger. It lasts at most EARLY_FREEZE_MAX_SEC
and is not repeated for as long after, so moderate pressure from other services
cannot hold deploys forever. A stall that outlasts the freeze by a cooldown
kills the daemon's largest build process first (anything in its cgroup not
named nix-daemon, i.e. not the listener nor a deploy's substitution worker),
before any unit is shed: on 2026-12-19 a remote build's npm step (749 MiB, through
`--store ssh-ng://rpi5`) stayed frozen in RAM while immich-server was stopped
and the trigger, one action per 10 s, fell behind until the watchdog reset.

Not sysrq f: it picks by oom_score, where T3's agents (adj 800) and
ryot-sandboxd (adj 1000) outrank everything. On 2026-11-11 it killed sleep,
bash and a 1 MiB ryot-sandboxd over and over until the watchdog reset.
"""

import ctypes
import os
import re
import select
import signal
import subprocess
import time
from collections import namedtuple

from ..logs import logger
from ..secrets import env_int, env_str

TAG = "psi-oom"

# Same 40 % as 4 s in 10 s, noticed within 5 s instead of 10.
STALL_MS = 2000
WINDOW_MS = 5000
# oom_reaper frees the victim in well under a second; let PSI settle before
# another kill counts against the same stall.
COOLDOWN_SEC = 10
# full avg10 (%) at which a busy nix-daemon is frozen without waiting for the
# trigger: freezing costs the services nothing.
FREEZE_FULL = 15.0
EARLY_FREEZE_MAX_SEC = 120
# The daemon's own processes: the listener and the per-client workers, which
# run substitutions (cachix-agent deploys). Builders run under other names.
DAEMON_COMM = "nix-daemon"
# zram compression ratio (5.3:1 on 2026-12-04, rounded down): a swapped KiB
# frees this fraction of RAM when its process dies.
SWAP_DIVISOR = 4
# Killing anything smaller does not end a stall.
MIN_VICTIM_MIB = 64
# How long a unit's kill marks its later processes as respawns.
RESPAWN_SEC = 600
# A shed unit comes back only after this long without a stall.
SHED_RESTORE_SEC = 900
# How long a stopping unit that still has processes holds off the kill.
SHED_STOP_GRACE_SEC = 30
# Cap on the restore delay multiplier of a unit that keeps bringing the stall back.
SHED_BACKOFF_MAX = 8
# Start attempts per shed unit before it is left to its socket or the next boot.
SHED_START_TRIES = 3
# Log PSI and the largest units this often, and every SNAPSHOT_BUSY_SEC while
# full avg10 is at least SNAPSHOT_BUSY_FULL (%). 0 turns the snapshot off.
SNAPSHOT_SEC = 60
SNAPSHOT_BUSY_SEC = 10
SNAPSHOT_BUSY_FULL = 10.0
SNAPSHOT_TOP = 5
DEFERRABLE_CGROUP = "/sys/fs/cgroup/system.slice/nix-daemon.service"

FULL_RE = re.compile(r"^full avg10=([\d.]+)", re.M)
SOME_RE = re.compile(r"^some avg10=([\d.]+)", re.M)
STATUS_RE = re.compile(r"^(Name|RssAnon|VmSwap):\s+(\S+)", re.M)
UNIT_RE = re.compile(r"[^/]+\.(?:service|scope)(?=/|$)")

# started: seconds since boot, the clock Guard runs on (CLOCK_BOOTTIME).
Proc = namedtuple("Proc", "pid name adj kib unit started")

MCL_CURRENT, MCL_FUTURE = 1, 2


class Config:
    pressure: str = "/proc/pressure/memory"
    stall_ms: int = STALL_MS
    window_ms: int = WINDOW_MS
    cooldown_sec: int = COOLDOWN_SEC
    min_victim_mib: int = MIN_VICTIM_MIB
    respawn_sec: int = RESPAWN_SEC
    cgroup: str = DEFERRABLE_CGROUP
    dry_run: bool = True
    last_resort: tuple = ()
    shed: tuple = ()
    shed_on_demand: tuple = ()
    shed_restore_sec: int = SHED_RESTORE_SEC
    snapshot_sec: int = SNAPSHOT_SEC
    freeze_full: float = FREEZE_FULL

    def __init__(self, **kw):
        for k, v in kw.items():
            setattr(self, k, v)

    @classmethod
    def from_env(cls, env=None):
        return cls(
            pressure=env_str("PSI_OOM_PRESSURE", cls.pressure, env),
            stall_ms=env_int("PSI_OOM_STALL_MS", STALL_MS, env),
            window_ms=env_int("PSI_OOM_WINDOW_MS", WINDOW_MS, env),
            cooldown_sec=env_int("PSI_OOM_COOLDOWN_SEC", COOLDOWN_SEC, env),
            min_victim_mib=env_int("PSI_OOM_MIN_VICTIM_MIB", MIN_VICTIM_MIB, env),
            respawn_sec=env_int("PSI_OOM_RESPAWN_SEC", RESPAWN_SEC, env),
            cgroup=env_str("PSI_OOM_CGROUP", DEFERRABLE_CGROUP, env),
            dry_run=env_str("PSI_OOM_DRY_RUN", "1", env) != "0",
            last_resort=tuple(env_str("PSI_OOM_LAST_RESORT", "", env).split()),
            shed=tuple(env_str("PSI_OOM_SHED", "", env).split()),
            shed_on_demand=tuple(env_str("PSI_OOM_SHED_ON_DEMAND", "", env).split()),
            shed_restore_sec=env_int("PSI_OOM_SHED_RESTORE_SEC", SHED_RESTORE_SEC, env),
            snapshot_sec=env_int("PSI_OOM_SNAPSHOT_SEC", SNAPSHOT_SEC, env),
            freeze_full=_env_float("PSI_OOM_FREEZE_FULL", FREEZE_FULL, env),
        )

    @property
    def trigger(self):
        # The kernel overwrites the last byte written with NUL; without our own
        # NUL it truncates the window (10000000 -> 1000000 < stall) and EINVALs.
        return f"full {self.stall_ms * 1000} {self.window_ms * 1000}\0"

    @property
    def thaw_sec(self):
        # The trigger fires at most once per window while a stall lasts, so two
        # quiet windows mean it is over.
        return 2 * self.window_ms / 1000


def _env_float(name, default, env):
    try:
        return float(env_str(name, "", env).strip())
    except ValueError:
        return default


def full_avg10(text):
    m = FULL_RE.search(text)
    return float(m[1]) if m else None


def some_avg10(text):
    m = SOME_RE.search(text)
    return float(m[1]) if m else None


def top_units(procs, n=SNAPSHOT_TOP):
    """The n units whose death frees the most RAM, as "unit MiB (processes)"."""
    size, count = {}, {}
    for p in procs:
        key = p.name if p.unit == "-" else p.unit
        size[key] = size.get(key, 0) + p.kib
        count[key] = count.get(key, 0) + 1
    top = sorted(size, key=size.get, reverse=True)[:n]
    return ", ".join(
        f"{u} {size[u] // 1024} MiB" + (f" ({count[u]})" if count[u] > 1 else "")
        for u in top
    )


def parse_status(text):
    """(name, RAM KiB its death frees) from /proc/<pid>/status; None for kernel threads."""
    fields = dict(STATUS_RE.findall(text))
    if "RssAnon" not in fields:
        return None
    swap = int(fields.get("VmSwap", 0))
    return fields.get("Name", "?"), int(fields["RssAnon"]) + swap // SWAP_DIVISOR


def parse_unit(text):
    """The innermost systemd unit in /proc/<pid>/cgroup, "-" if none."""
    units = UNIT_RE.findall(text.rsplit("::", 1)[-1])
    return units[-1] if units else "-"


def parse_started(text, ticks):
    """Seconds since boot at which the process started, from /proc/<pid>/stat."""
    # comm may hold spaces and parens; starttime is field 22, 20th after it.
    return int(text.rsplit(")", 1)[1].split()[19]) / ticks


def scan_procs(root="/proc", ticks=None):
    """Yield a Proc for every user process."""
    ticks = ticks or os.sysconf("SC_CLK_TCK")
    for entry in os.listdir(root):
        if not entry.isdigit():
            continue
        try:
            with open(f"{root}/{entry}/status") as f:
                parsed = parse_status(f.read())
            if not parsed:
                continue
            with open(f"{root}/{entry}/oom_score_adj") as f:
                adj = int(f.read())
            with open(f"{root}/{entry}/cgroup") as f:
                unit = parse_unit(f.read())
            with open(f"{root}/{entry}/stat") as f:
                started = parse_started(f.read(), ticks)
        except (OSError, ValueError, IndexError):
            continue  # exited mid-scan
        yield Proc(int(entry), parsed[0], adj, parsed[1], unit, started)


def pick_victim(procs, min_kib, self_pid, killed=None, last_resort=()):
    """Process freeing the most RAM, not protected by a negative oom_score_adj.

    killed maps unit -> when it was last killed; a process of that unit started
    since is a respawn, taken only when nothing else qualifies. A process of a
    last_resort unit is taken after every other non-respawn. Returns
    (proc, respawn) or None.
    """
    killed = killed or {}
    best = {}
    for p in procs:
        if p.pid in (1, self_pid) or p.adj < 0 or p.kib < min_kib:
            continue
        respawn = p.unit in killed and p.started >= killed[p.unit]
        tier = 2 if respawn else 1 if p.unit in last_resort else 0
        if tier not in best or p.kib > best[tier].kib:
            best[tier] = p
    for tier in (0, 1, 2):
        if tier in best:
            return best[tier], tier == 2
    return None


def pick_shed(procs, shed, excluded):
    """(unit, KiB) of the largest unit of shed that still has processes, or None."""
    size = {}
    for p in procs:
        if p.unit in shed and p.unit not in excluded:
            size[p.unit] = size.get(p.unit, 0) + p.kib
    if not size:
        return None
    unit = max(size, key=size.get)
    return unit, size[unit]


class Cgroup:
    """The deferrable work: freezable through cgroup v2, no memory controller needed."""

    def __init__(self, path):
        self.path = path

    def busy(self):
        """A worker besides the daemon itself, i.e. a client is being served."""
        try:
            with open(f"{self.path}/cgroup.procs") as f:
                return len(f.read().split()) > 1
        except OSError:
            return False  # socket-activated and idle

    def freeze(self, on):
        try:
            with open(f"{self.path}/cgroup.freeze", "w") as f:
                f.write("1" if on else "0")
        except OSError:
            pass


class Guard:
    """Freeze the deferrable cgroup first; kill only if the stall outlasts it."""

    def __init__(
        self, cfg, *, read, procs, kill, deferrable, log, systemctl=None, clock=None
    ):
        self.cfg, self.read, self.procs, self.kill = cfg, read, procs, kill
        self.deferrable, self.log = deferrable, log
        self.systemctl = systemctl or (lambda *a: True)
        self.clock = clock or (lambda: time.clock_gettime(time.CLOCK_BOOTTIME))
        self.shed = []  # units stopped by us, in order, to start again
        # unit -> (first stop request, when systemctl accepted it): processes
        # started before the second are the ones still stopping
        self.stop_at = {}
        self.start_tries = {}  # unit -> failed start requests
        self.restored = {}  # unit -> when it was last started again
        self.backoff = {}  # unit -> restore delay multiplier
        self.last_action = float("-inf")
        self.last_stall = float("-inf")
        self.last_high = float("-inf")  # full avg10 last at freeze_full or above
        self.frozen = False
        self.frozen_at = float("-inf")
        self.early = False  # the current freeze came from early_freeze
        self.early_until = float("-inf")  # no new early freeze before this
        self.killed = {}  # unit -> time of its last kill
        self.last_snapshot = float("-inf")

    def snapshot(self, now):
        """Log PSI and the largest units, more often while the stall builds."""
        if self.cfg.snapshot_sec <= 0:
            return
        text = self.read()
        full = full_avg10(text) or 0.0
        busy = full >= SNAPSHOT_BUSY_FULL
        every = (
            min(SNAPSHOT_BUSY_SEC, self.cfg.snapshot_sec)
            if busy
            else self.cfg.snapshot_sec
        )
        if now - self.last_snapshot < every:
            return
        self.last_snapshot = now
        self.log(
            f"pressure some avg10={some_avg10(text)} full avg10={full}; "
            f"largest: {top_units(self.procs())}"
        )

    def _largest(self, procs, now):
        """Suffix naming the largest units; an action stands in for a snapshot."""
        self.last_snapshot = now
        return f"; largest: {top_units(procs)}"

    def on_stall(self, now):
        self.last_stall = now
        if now - self.last_action < self.cfg.cooldown_sec:
            return
        avg = full_avg10(self.read())
        if not self.frozen and self.deferrable.busy():
            self.last_action = now
            if self.cfg.dry_run:
                self.log(
                    f"memory stall (full avg10={avg}): would freeze nix-daemon (dry run)"
                )
                return
            self.deferrable.freeze(True)
            self.frozen, self.frozen_at, self.early = True, now, False
            self.log(f"memory stall (full avg10={avg}): froze nix-daemon")
            return
        # The freeze gets a cooldown to end the stall before its build dies.
        if (
            self.frozen
            and now - self.frozen_at >= self.cfg.cooldown_sec
            and self._kill_frozen(now, avg)
        ):
            return
        if self._shed(now, avg):
            return
        self._kill(now, avg)

    def early_freeze(self, now):
        """Freeze a busy nix-daemon once full avg10 reaches freeze_full."""
        avg = full_avg10(self.read()) or 0.0
        if avg < self.cfg.freeze_full:
            return
        self.last_high = now
        if self.frozen or now < self.early_until or not self.deferrable.busy():
            return
        self.early_until = now + EARLY_FREEZE_MAX_SEC
        if self.cfg.dry_run:
            self.log(
                f"memory pressure (full avg10={avg}): would freeze nix-daemon early (dry run)"
            )
            return
        self.deferrable.freeze(True)
        self.frozen, self.frozen_at, self.early = True, now, True
        # Like a trigger's freeze, it is an action: the next one waits a cooldown.
        self.last_action = now
        self.log(f"memory pressure (full avg10={avg}): froze nix-daemon early")

    def _kill_frozen(self, now, avg):
        """SIGKILL the frozen daemon's largest build process; False if none qualifies."""
        unit = os.path.basename(self.cfg.cgroup)
        procs = list(self.procs())
        workers = [
            p
            for p in procs
            if p.unit == unit
            and p.name != DAEMON_COMM
            and p.kib >= self.cfg.min_victim_mib * 1024
        ]
        if not workers:
            return False
        p = max(workers, key=lambda w: w.kib)
        try:
            self.kill(p.pid)
        except ProcessLookupError:
            return False
        self.last_action = now
        self.log(
            f"memory stall (full avg10={avg}): killed frozen {unit} {p.name} "
            f"(pid {p.pid}, {p.kib // 1024} MiB RAM)" + self._largest(procs, now)
        )
        return True

    def on_quiet(self, now):
        # An early freeze ends after EARLY_FREEZE_MAX_SEC whatever avg10 says.
        early_over = self.early and now - self.frozen_at >= EARLY_FREEZE_MAX_SEC
        high = float("-inf") if early_over else self.last_high
        calm = now - max(self.last_stall, high)
        if self.frozen and calm >= self.cfg.thaw_sec:
            if early_over:
                # Pressure that outlasted the cap is not the daemon's: let it run.
                self.early_until = now + EARLY_FREEZE_MAX_SEC
            self.thaw()
        # One at a time, so a restore that brings the stall back stops there.
        quiet = now - self.last_stall
        if not self.shed:
            if quiet >= self.cfg.shed_restore_sec:
                self.stop_at.clear()
            return
        if now - self.last_action < self.cfg.cooldown_sec:
            return
        due = [u for u in reversed(self.shed) if quiet >= self.restore_after(u)]
        if due:
            self.last_action = now
            self.restore_one(due[0], now)

    def restore_after(self, unit):
        return self.cfg.shed_restore_sec * self.backoff.get(unit, 1)

    def restore_one(self, unit=None, now=None):
        unit = unit or self.shed[-1]
        self.shed.remove(unit)
        if unit in self.cfg.shed_on_demand:
            self.stop_at.pop(unit, None)
            self.log(f"stall over: {unit} left to its socket")
            return
        if self.systemctl("start", unit):
            self.stop_at.pop(unit, None)
            self.start_tries.pop(unit, None)
            self.restored[unit] = self.clock() if now is None else now
            self.log(f"stall over: started {unit} again")
            return
        tries = self.start_tries.get(unit, 0) + 1
        if tries < SHED_START_TRIES:
            self.start_tries[unit] = tries
            self.shed.insert(0, unit)
            self.log(f"stall over: start of {unit} failed, will retry")
        else:
            self.start_tries.pop(unit, None)
            self.log(f"stall over: start of {unit} failed {tries} times, giving up")

    def restore_all(self):
        while self.shed:
            self.restore_one()

    def _shed(self, now, avg):
        """Stop the largest shed unit that still has processes; False to kill.

        A unit asked to stop less than SHED_STOP_GRACE_SEC ago is asked again
        (--no-block, or its socket woke it) and holds off the kill meanwhile.
        """
        procs = list(self.procs())
        # Only processes older than the request are still stopping; newer ones
        # mean its socket woke it again, which is a new stop.
        stopping = {
            p.unit
            for p in procs
            if p.unit in self.stop_at and p.started <= self.stop_at[p.unit][1]
        }
        for u in [u for u in self.stop_at if u not in stopping]:
            del self.stop_at[u]
        failed = set()  # this stall only: the next one asks again
        while True:
            given_up = failed | {
                u
                for u, (t, _) in self.stop_at.items()
                if now - t >= SHED_STOP_GRACE_SEC
            }
            picked = pick_shed(procs, self.cfg.shed, given_up)
            if picked is None:
                return False
            unit, kib = picked
            what = f"{unit} ({kib // 1024} MiB RAM)"
            if self.cfg.dry_run:
                self.last_action = now
                self.log(
                    f"memory stall (full avg10={avg}): would stop {what} (dry run)"
                )
                return True
            if not self.systemctl("stop", unit):
                failed.add(unit)
                self.log(f"memory stall (full avg10={avg}): stop of {unit} failed")
                continue
            self.last_action = now
            if unit in self.stop_at:
                # The deadline stays; the repeat covers what runs now.
                self.stop_at[unit] = (self.stop_at[unit][0], self.clock())
                self.log(f"memory stall (full avg10={avg}): {what} still stopping")
                return True
            self.stop_at[unit] = (now, self.clock())
            if unit not in self.shed:
                self.shed.append(unit)
                self._back_off(unit, now)
            self.log(
                f"memory stall (full avg10={avg}): stopped {what}"
                + self._largest(procs, now)
            )
            return True

    def _back_off(self, unit, now):
        """Double the restore delay of a unit whose last restore brought the stall back."""
        since = now - self.restored.pop(unit, float("-inf"))
        if since < 2 * self.cfg.shed_restore_sec:
            self.backoff[unit] = min(2 * self.backoff.get(unit, 1), SHED_BACKOFF_MAX)
        else:
            self.backoff.pop(unit, None)

    def thaw(self):
        self.deferrable.freeze(False)
        if self.frozen:
            self.log("stall over: thawed nix-daemon")
        self.frozen = self.early = False

    def _kill(self, now, avg):
        self.killed = {
            u: t for u, t in self.killed.items() if now - t < self.cfg.respawn_sec
        }
        procs = list(self.procs())
        victim = pick_victim(
            procs,
            self.cfg.min_victim_mib * 1024,
            os.getpid(),
            self.killed,
            self.cfg.last_resort,
        )
        if victim is None:
            self.log(
                f"memory stall (full avg10={avg}): no process >= {self.cfg.min_victim_mib} MiB"
            )
            self.last_action = now
            return
        p, respawn = victim
        what = f"{p.unit} {p.name} (pid {p.pid}, {p.kib // 1024} MiB RAM)"
        if respawn:
            what += ", a respawn: nothing else qualifies"
        if self.cfg.dry_run:
            self.log(f"memory stall (full avg10={avg}): would kill {what} (dry run)")
            self.last_action = now
            return
        try:
            self.kill(p.pid)
        except ProcessLookupError:
            return
        self.log(
            f"memory stall (full avg10={avg}): killed {what}"
            + self._largest(procs, now)
        )
        self.last_action = now
        if p.unit != "-":
            self.killed[p.unit] = now


def _exit_on_term(*_):
    raise SystemExit(0)


def lock_memory(log):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.mlockall(MCL_CURRENT | MCL_FUTURE) != 0:
        log(f"mlockall failed: {os.strerror(ctypes.get_errno())}")


def main(argv=None, env=None, log=None):
    cfg = Config.from_env(env)
    if log is None:
        tagged = logger(TAG)

        def log(msg):
            tagged(f"{time.strftime('%H:%M:%S')} {msg}")

    # Under thrash this process must not wait on its own pages.
    lock_memory(log)

    fd = os.open(cfg.pressure, os.O_RDWR | os.O_NONBLOCK)
    os.write(fd, cfg.trigger.encode())
    poller = select.poll()
    poller.register(fd, select.POLLPRI)
    log(f"armed: {cfg.trigger.rstrip(chr(0))} on {cfg.pressure}, dry_run={cfg.dry_run}")

    def read():
        with open(cfg.pressure) as f:
            return f.read()

    def kill(pid):
        os.kill(pid, signal.SIGKILL)

    def systemctl(verb, unit):
        # --no-block: a stop waits on the unit's own shutdown, which a stall slows.
        cmd = ["systemctl", verb, "--no-block", unit]
        return subprocess.run(cmd, check=False).returncode == 0

    # Process start times in /proc count from boot.
    def now():
        return time.clock_gettime(time.CLOCK_BOOTTIME)

    guard = Guard(
        cfg,
        read=read,
        procs=scan_procs,
        kill=kill,
        deferrable=Cgroup(cfg.cgroup),
        log=log,
        systemctl=systemctl,
        clock=now,
    )
    # A freeze left by a previous run would hold every nix client forever, and
    # `finally` only runs on SIGTERM once it raises.
    guard.thaw()
    signal.signal(signal.SIGTERM, _exit_on_term)
    try:
        while True:
            events = poller.poll(cfg.window_ms)
            for _, ev in events:
                if ev & select.POLLERR:
                    raise SystemExit("PSI trigger closed")
                guard.on_stall(now())
            guard.early_freeze(now())
            guard.on_quiet(now())
            guard.snapshot(now())
    finally:
        guard.thaw()
        # A restart would forget them, leaving them down until the next boot.
        guard.restore_all()


if __name__ == "__main__":
    main()
