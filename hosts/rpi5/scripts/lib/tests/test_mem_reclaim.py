import errno
import os

import pytest

from nicos_scripts.monitoring.mem_reclaim import (
    MIB,
    Config,
    Reclaimer,
    full_avg10,
    leaf_services,
    main,
    some_total,
    step_bytes,
    swap_free_pct,
)

SYS = "/sys/fs/cgroup/system.slice"


def pressure(total, full=0.0):
    return (
        f"some avg10=0.00 avg60=0.00 avg300=0.00 total={total}\n"
        f"full avg10={full:.2f} avg60=0.00 avg300=0.00 total=0\n"
    )


MEMINFO = "SwapTotal:  8000000 kB\nSwapFree:   6000000 kB\n"


def test_config_defaults_to_dry_run():
    assert Config.from_env({}).dry_run is True
    assert Config.from_env({"MEM_RECLAIM_DRY_RUN": "0"}).dry_run is False


def test_config_reads_env_and_survives_garbage():
    cfg = Config.from_env(
        {
            "MEM_RECLAIM_RATIO": "0.002",
            "MEM_RECLAIM_MIN_MIB": "x",
            "MEM_RECLAIM_EXCLUDE": "blocky.service redis-*",
        }
    )
    assert cfg.ratio == 0.002
    assert cfg.min_mib == 32
    assert cfg.exclude == ("blocky.service", "redis-*")
    assert cfg.roots == Config.roots


def test_parsers():
    assert some_total(pressure(1234)) == 1234
    assert some_total("") is None
    assert full_avg10(pressure(0, 12.5)) == 12.5
    assert swap_free_pct(MEMINFO) == 75.0
    assert swap_free_pct("") == 100.0


def test_step_formula():
    cfg = Config(ratio=0.01, psi_threshold=1.0, max_step_mib=16, min_mib=32)
    assert step_bytes(100 * MIB, 0.0, cfg) == 1 * MIB
    assert step_bytes(100 * MIB, 0.5, cfg) == MIB // 2
    assert step_bytes(100 * MIB, 2.0, cfg) == 0  # hot: back off
    assert step_bytes(10 * MIB, 0.0, cfg) == 0  # below min
    assert step_bytes(4000 * MIB, 0.0, cfg) == 16 * MIB  # capped
    assert step_bytes(100 * MIB, 0.0, cfg, gentle=True) == MIB // 4


def test_leaf_services(tmp_path):
    for d in (
        "system.slice/a.service",
        "system.slice/b.service/sub",
        "system.slice/session-1.scope",
        "user.slice/user-1001.slice/user@1001.service/app.slice/hermes.service",
    ):
        (tmp_path / d).mkdir(parents=True)
    found = leaf_services(
        [str(tmp_path / "system.slice"), str(tmp_path / "user.slice")]
    )
    names = sorted(os.path.basename(p) for p in found)
    # user@1001.service holds a service: its child is the target, not it
    assert names == ["a.service", "b.service", "hermes.service"]
    assert all(isinstance(i, int) for i in found.values())


class FakeSys:
    """Cgroup files as a dict; clock advanced by hand."""

    def __init__(self):
        self.files = {
            "/proc/pressure/memory": pressure(0, 5.0),
            "/proc/meminfo": MEMINFO,
        }
        self.cgroups = {}
        self.writes = []
        self.now = 1000.0
        self.fail = None

    def add(self, unit, mib, total=0, inode=1):
        path = f"{SYS}/{unit}"
        self.cgroups[path] = inode
        self.files[f"{path}/memory.current"] = str(mib * MIB)
        self.files[f"{path}/memory.pressure"] = pressure(total)
        return path

    def stall(self, unit, total):
        self.files[f"{SYS}/{unit}/memory.pressure"] = pressure(total)

    def read(self, path):
        return self.files.get(path)

    def write(self, path, text):
        if self.fail:
            raise OSError(self.fail, os.strerror(self.fail))
        self.writes.append((os.path.basename(os.path.dirname(path)), int(text)))

    def scan(self, roots):
        return dict(self.cgroups)


@pytest.fixture
def sys_(logged):
    return FakeSys()


def make(sys_, logged, **kw):
    lines, log = logged
    base = dict(
        dry_run=False,
        interval_sec=6,
        ratio=0.01,
        psi_threshold=1.0,
        warmup_sec=0,
        summary_sec=60,
        exclude=("blocky.service",),
        gentle=("t3code.service",),
    )
    base.update(kw)
    r = Reclaimer(
        Config(**base),
        read=sys_.read,
        write=sys_.write,
        scan=sys_.scan,
        log=log,
        clock=lambda: sys_.now,
    )
    return r, lines


def run(r, sys_, ticks=1):
    for _ in range(ticks):
        r.tick()
        sys_.now += 6


def test_idle_unit_is_reclaimed_after_baseline(sys_, logged):
    sys_.add("home-assistant.service", 400)
    r, _ = make(sys_, logged)
    run(r, sys_)  # first pass only records the pressure baseline
    assert sys_.writes == []
    run(r, sys_)
    assert sys_.writes == [("home-assistant.service", 4 * MIB)]


def test_hot_unit_backs_off(sys_, logged):
    sys_.add("t3code.service", 1200)
    r, lines = make(sys_, logged)
    run(r, sys_)
    sys_.stall("t3code.service", 6_000_000)  # stalled the whole 6 s: 100 %
    run(r, sys_)
    assert sys_.writes == []
    assert r.stats.backed_off["t3code.service"] == pytest.approx(100.0)


def test_gentle_and_excluded(sys_, logged):
    sys_.add("t3code.service", 1000)
    sys_.add("blocky.service", 1000)
    r, _ = make(sys_, logged)
    run(r, sys_, 2)
    assert sys_.writes == [("t3code.service", int(1000 * MIB * 0.01 * 0.25))]


def test_warmup_and_restart_by_inode(sys_, logged):
    sys_.add("sure-web.service", 300)
    r, _ = make(sys_, logged, warmup_sec=30)
    run(r, sys_, 5)  # 24 s: still warming up
    assert sys_.writes == []
    run(r, sys_)
    assert len(sys_.writes) == 1
    sys_.add("sure-web.service", 300, inode=2)  # restarted: new cgroup
    sys_.writes.clear()
    run(r, sys_, 3)
    assert sys_.writes == []


def test_vanished_cgroup_is_forgotten(sys_, logged):
    path = sys_.add("immich-server.service", 500)
    r, _ = make(sys_, logged)
    run(r, sys_)
    del sys_.cgroups[path]
    run(r, sys_)
    assert path not in r.seen


@pytest.mark.parametrize(
    "setup,reason",
    [
        (
            lambda s: s.files.update({"/proc/pressure/memory": pressure(0, 35.0)}),
            "global full",
        ),
        (
            lambda s: s.files.update(
                {f"{SYS}/nix-daemon.service/cgroup.events": "populated 1\nfrozen 1\n"}
            ),
            "nix-daemon frozen",
        ),
        (
            lambda s: s.files.update(
                {"/proc/meminfo": "SwapTotal: 100 kB\nSwapFree: 5 kB\n"}
            ),
            "swap nearly full",
        ),
    ],
)
def test_guards_pause_and_hold(sys_, logged, setup, reason):
    sys_.add("home-assistant.service", 400)
    r, _ = make(sys_, logged, hold_sec=30)
    run(r, sys_)
    setup(sys_)
    run(r, sys_)
    assert sys_.writes == []
    assert reason in r.stats.reasons
    # condition cleared, but the hold lasts 30 s
    sys_.files["/proc/pressure/memory"] = pressure(0, 1.0)
    sys_.files.pop(f"{SYS}/nix-daemon.service/cgroup.events", None)
    sys_.files["/proc/meminfo"] = MEMINFO
    run(r, sys_, 4)
    assert sys_.writes == []
    run(r, sys_, 2)
    assert sys_.writes


def test_pass_budget_largest_first(sys_, logged):
    for i in range(5):
        sys_.add(f"s{i}.service", 1000 + i)
    r, _ = make(sys_, logged, ratio=0.01, pass_mib=25)
    run(r, sys_, 2)
    assert [u for u, _ in sys_.writes] == ["s4.service", "s3.service", "s2.service"]
    assert sum(n for _, n in sys_.writes) == 25 * MIB


def test_dry_run_never_writes(sys_, logged):
    sys_.add("home-assistant.service", 400)
    r, _ = make(sys_, logged, dry_run=True)
    run(r, sys_, 3)
    assert sys_.writes == []
    assert r.stats.bytes["home-assistant.service"] == 8 * MIB


def test_write_errors(sys_, logged):
    sys_.add("home-assistant.service", 400)
    r, lines = make(sys_, logged)
    run(r, sys_)
    sys_.fail = errno.EAGAIN
    run(r, sys_)
    assert r.stats.partial == 1
    sys_.fail = errno.ENOENT
    run(r, sys_)
    sys_.fail = errno.EACCES
    run(r, sys_)
    assert any("memory.reclaim failed" in line for line in lines)


def test_one_summary_line_per_window(sys_, logged):
    sys_.add("home-assistant.service", 400)
    sys_.add("t3code.service", 1200)
    r, lines = make(sys_, logged)
    for i in range(11):
        sys_.stall("t3code.service", i * 600_000)  # 10 % of every pass
        run(r, sys_)
    assert len(lines) == 1
    assert lines[0].startswith(
        "reclaimed 40.0 MiB from 1 cgroups (home-assistant.service 40.0)"
    )
    assert "backed off 1 (t3code.service 10.0%)" in lines[0]
    assert "global full avg10 max 5%" in lines[0]
    assert r.stats.bytes == {}


def test_main_dry_run_duration(monkeypatch, logged):
    lines, log = logged
    clock = [0.0]
    monkeypatch.setattr(
        "nicos_scripts.monitoring.mem_reclaim.time.clock_gettime", lambda _: clock[0]
    )

    def sleep(s):
        clock[0] += s

    env = {"MEM_RECLAIM_DRY_RUN": "0", "MEM_RECLAIM_ROOTS": "/nonexistent"}
    main(["--dry-run", "--duration", "12"], env=env, log=log, sleep=sleep)
    assert "dry_run=True" in lines[0]
    assert lines[-1].startswith("would reclaim 0.0 MiB from 0 cgroups")
