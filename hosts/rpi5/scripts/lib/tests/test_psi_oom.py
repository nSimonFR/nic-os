from nicos_scripts.monitoring.psi_oom import (
    Cgroup,
    Config,
    Guard,
    Proc,
    full_avg10,
    parse_started,
    parse_status,
    parse_unit,
    pick_shed,
    pick_victim,
    scan_procs,
    some_avg10,
    top_units,
)

PRESSURE = (
    "some avg10=61.20 avg60=40.00 avg300=12.00 total=123\n"
    "full avg10=45.50 avg60=30.00 avg300=9.00 total=99\n"
)


def test_config_defaults_to_dry_run():
    assert Config.from_env({}).dry_run is True
    assert Config.from_env({"PSI_OOM_DRY_RUN": "0"}).dry_run is False


def test_trigger_is_in_microseconds():
    cfg = Config.from_env({"PSI_OOM_STALL_MS": "3000", "PSI_OOM_WINDOW_MS": "8000"})
    assert cfg.trigger == "full 3000000 8000000\0"


def test_full_avg10():
    assert full_avg10(PRESSURE) == 45.5
    assert full_avg10("") is None


MIB = 1024

# The 2026-11-11 shape: a tiny adj-1000 sidecar and an adj-800 agent outrank
# the real consumer under sysrq f.
PROCS = [
    Proc(10, "ryot-sandboxd", 1000, 1 * MIB, "ryot.service", 0.0),
    Proc(20, ".claude-wrapped", 800, 90 * MIB, "t3code.service", 0.0),
    Proc(30, "immich", 0, 400 * MIB, "immich-server.service", 0.0),
    Proc(40, "sshd", -1000, 900 * MIB, "sshd.service", 0.0),
]


def test_parse_status():
    text = "Name:\tbun\nVmRSS:\t 300 kB\nRssAnon:\t 200 kB\nVmSwap:\t 50 kB\n"
    assert parse_status(text) == ("bun", 212)
    assert parse_status("Name:\tkthreadd\n") is None


def test_parse_unit():
    assert parse_unit("0::/system.slice/sure-web.service\n") == "sure-web.service"
    user = "0::/user.slice/user-1001.slice/user@1001.service/app.slice/hermes.service"
    assert parse_unit(user) == "hermes.service"
    assert parse_unit("0::/system.slice/session-4.scope/x") == "session-4.scope"
    assert parse_unit("0::/\n") == "-"


def test_parse_started():
    stat = "42 (a) b (c) S " + " ".join(["1"] * 18) + " 1234 99\n"
    assert parse_started(stat, 100) == 12.34


def test_pick_victim_by_size_not_adj():
    assert pick_victim(PROCS, 64 * MIB, 99) == (PROCS[2], False)


def test_pick_victim_skips_self_and_small():
    assert pick_victim(PROCS, 64 * MIB, 30) == (PROCS[1], False)
    assert pick_victim(PROCS, 500 * MIB, 99) is None


def test_respawn_is_skipped_for_another_unit():
    respawned = PROCS[2]._replace(started=150.0)
    procs = [PROCS[1], respawned]
    assert pick_victim(procs, 64 * MIB, 99, {"immich-server.service": 100.0}) == (
        PROCS[1],
        False,
    )


def test_process_older_than_its_units_kill_is_no_respawn():
    # Two agent sessions share t3code.service; killing one spares the other no less.
    assert pick_victim(PROCS, 64 * MIB, 99, {"immich-server.service": 100.0}) == (
        PROCS[2],
        False,
    )


def test_respawn_taken_when_nothing_else_qualifies():
    respawned = PROCS[2]._replace(started=150.0)
    assert pick_victim([respawned], 64 * MIB, 99, {"immich-server.service": 100.0}) == (
        respawned,
        True,
    )


HERMES = Proc(50, "hermes", 0, 400 * MIB, "hermes.service", 0.0)
HASS = Proc(60, "hass", 0, 200 * MIB, "home-assistant.service", 0.0)


def test_config_last_resort():
    cfg = Config.from_env({"PSI_OOM_LAST_RESORT": "hermes.service  foo.service"})
    assert cfg.last_resort == ("hermes.service", "foo.service")
    assert Config.from_env({}).last_resort == ()


def test_last_resort_taken_after_smaller_processes():
    procs = [HERMES, HASS]
    assert pick_victim(procs, 64 * MIB, 99, last_resort=("hermes.service",)) == (
        HASS,
        False,
    )
    assert pick_victim(procs, 64 * MIB, 99) == (HERMES, False)


def test_last_resort_taken_before_respawns():
    respawned = HASS._replace(started=150.0)
    killed = {"home-assistant.service": 100.0}
    assert pick_victim(
        [HERMES, respawned], 64 * MIB, 99, killed, ("hermes.service",)
    ) == (HERMES, False)


TAILSCALED = Proc(70, ".tailscaled-wra", 0, 70 * MIB, "tailscaled.service", 10.0)
SSH_CHILD = Proc(71, "nix", 0, 200 * MIB, "tailscaled.service", 90.0)


def test_config_protect():
    cfg = Config.from_env({"PSI_OOM_PROTECT": "tailscaled.service blocky.service"})
    assert cfg.protect == ("tailscaled.service", "blocky.service")
    assert Config.from_env({}).protect == ()


def test_stall_never_kills_a_protected_main_process(logged):
    _, log = logged
    unprotected, kills, _ = guard(log, procs=[TAILSCALED])
    unprotected.on_stall(100.0)
    assert kills == [70]
    g, kills, _ = guard(log, procs=[TAILSCALED], protect=("tailscaled.service",))
    g.on_stall(100.0)
    assert kills == []


def test_ssh_session_of_a_protected_unit_is_still_a_victim(logged):
    _, log = logged
    g, kills, _ = guard(
        log, procs=[SSH_CHILD, TAILSCALED], protect=("tailscaled.service",)
    )
    g.on_stall(100.0)
    assert kills == [71]


def test_scan_procs(tmp_path):
    stat = "7 (bun) S " + " ".join(["1"] * 18) + " 500 0\n"
    for pid, status, adj in [
        ("7", "Name:\tbun\nRssAnon:\t 100 kB\nVmSwap:\t 5 kB\n", "800"),
        ("2", "Name:\tkthreadd\n", "0"),
    ]:
        (tmp_path / pid).mkdir()
        (tmp_path / pid / "status").write_text(status)
        (tmp_path / pid / "oom_score_adj").write_text(adj)
        (tmp_path / pid / "cgroup").write_text("0::/system.slice/bun.service\n")
        (tmp_path / pid / "stat").write_text(stat)
    (tmp_path / "8").mkdir()  # exited mid-scan
    (tmp_path / "self").mkdir()
    assert list(scan_procs(str(tmp_path), ticks=100)) == [
        Proc(7, "bun", 800, 101, "bun.service", 5.0)
    ]


class FakeCgroup:
    def __init__(self, busy=False):
        self.is_busy, self.writes = busy, []

    def busy(self):
        return self.is_busy

    def freeze(self, on):
        self.writes.append(on)


def guard(logged, procs=PROCS, busy=False, calls=None, **cfg):
    kills = []
    cg = FakeCgroup(busy)
    g = Guard(
        Config(**{"dry_run": False, "cooldown_sec": 10, **cfg}),
        read=lambda: PRESSURE,
        procs=lambda: procs,
        kill=kills.append,
        deferrable=cg,
        log=logged,
        systemctl=(lambda *a: calls.append(a)) if calls is not None else None,
    )
    return g, kills, cg


def test_stall_spares_last_resort_unit(logged):
    lines, log = logged
    g, kills, _ = guard(log, procs=[HERMES, HASS], last_resort=("hermes.service",))
    g.on_stall(100.0)
    assert kills == [60]


def test_stall_kills_largest(logged):
    lines, log = logged
    g, kills, _ = guard(log)
    g.on_stall(100.0)
    assert kills == [30]
    assert "full avg10=45.5" in lines[0]
    assert "immich-server.service immich (pid 30, 400 MiB" in lines[0]


def test_respawned_unit_is_passed_over(logged):
    lines, log = logged
    procs = list(PROCS)
    g, kills, _ = guard(log, procs=procs)
    g.on_stall(100.0)
    assert kills == [30]
    procs[2] = PROCS[2]._replace(pid=31, started=105.0)  # systemd restarted it
    g.on_stall(110.0)
    assert kills == [30, 20]
    assert "t3code.service" in lines[1]


def test_respawn_window_expires(logged):
    _, log = logged
    procs = list(PROCS)
    g, kills, _ = guard(log, procs=procs, respawn_sec=600)
    g.on_stall(100.0)
    procs[2] = PROCS[2]._replace(pid=31, started=105.0)
    g.on_stall(700.0)
    assert kills == [30, 31]


def test_no_large_victim_kills_nothing(logged):
    lines, log = logged
    g, kills, _ = guard(log, procs=PROCS[:1])
    g.on_stall(100.0)
    assert kills == []
    assert "no process" in lines[0]


def test_cooldown_skips_second_kill(logged):
    _, log = logged
    g, kills, _ = guard(log)
    g.on_stall(100.0)
    g.on_stall(105.0)
    assert kills == [30]
    g.on_stall(110.0)
    assert kills == [30, 30]


def test_dry_run_never_kills_or_freezes(logged):
    lines, log = logged
    g, kills, cg = guard(log, dry_run=True)
    g.on_stall(1.0)
    assert (kills, cg.writes) == ([], [])
    assert "dry run" in lines[0]
    g, kills, cg = guard(log, dry_run=True, busy=True)
    g.on_stall(1.0)
    assert (kills, cg.writes) == ([], [])
    assert "would freeze" in lines[1]


def test_busy_daemon_is_frozen_before_anything_is_killed(logged):
    lines, log = logged
    g, kills, cg = guard(log, busy=True)
    g.on_stall(100.0)
    assert (kills, cg.writes, g.frozen) == ([], [True], True)
    assert "froze nix-daemon" in lines[0]


def test_stall_that_outlasts_the_freeze_kills(logged):
    _, log = logged
    g, kills, cg = guard(log, busy=True)
    g.on_stall(100.0)
    g.on_stall(105.0)  # cooldown
    assert kills == []
    g.on_stall(110.0)
    assert (kills, cg.writes) == ([30], [True])


def test_thaw_after_two_quiet_windows(logged):
    lines, log = logged
    g, _, cg = guard(log, busy=True, window_ms=10000)
    g.on_stall(100.0)
    g.on_quiet(119.0)
    assert cg.writes == [True]
    g.on_quiet(120.0)
    assert (cg.writes, g.frozen) == ([True, False], False)
    assert "thawed" in lines[-1]


def test_idle_daemon_is_not_frozen(logged):
    _, log = logged
    g, kills, cg = guard(log, busy=False)
    g.on_stall(100.0)
    assert (kills, cg.writes) == ([30], [])


def test_cgroup_busy_and_freeze(tmp_path):
    cg = Cgroup(str(tmp_path))
    assert cg.busy() is False  # no cgroup: socket-activated and idle
    (tmp_path / "cgroup.procs").write_text("100\n")
    assert cg.busy() is False  # the daemon alone
    (tmp_path / "cgroup.procs").write_text("100\n200\n")
    assert cg.busy() is True
    cg.freeze(True)
    assert (tmp_path / "cgroup.freeze").read_text() == "1"
    cg.freeze(False)
    assert (tmp_path / "cgroup.freeze").read_text() == "0"
    Cgroup(str(tmp_path / "missing")).freeze(True)  # no error


HOMEPAGE = Proc(70, "next-server", 0, 120 * MIB, "homepage-dashboard.service", 0.0)
IMMICH_API = Proc(31, "immich-api", 0, 300 * MIB, "immich-server.service", 0.0)
SHED = ("homepage-dashboard.service", "immich-server.service")


def shed_guard(logged, procs, fail=(), stuck=(), accepted_after=0.0, **cfg):
    """A Guard whose systemctl stop removes the unit's processes, unless stuck."""
    calls = []

    def systemctl(verb, unit):
        calls.append((verb, unit))
        if (verb, unit) in fail:
            return False
        if verb == "stop" and unit not in stuck:
            procs[:] = [p for p in procs if p.unit != unit]
        return True

    g = Guard(
        Config(**{"dry_run": False, "cooldown_sec": 10, "shed": SHED, **cfg}),
        read=lambda: PRESSURE,
        procs=lambda: procs,
        kill=lambda pid: calls.append(("kill", pid)),
        deferrable=FakeCgroup(False),
        log=logged,
        systemctl=systemctl,
        clock=lambda: g.last_action + accepted_after,
    )
    return g, calls


def test_config_shed():
    cfg = Config.from_env({"PSI_OOM_SHED": "a.service b.service"})
    assert cfg.shed == ("a.service", "b.service")
    assert Config.from_env({}).shed == ()
    assert Config.from_env({"PSI_OOM_SHED_RESTORE_SEC": "60"}).shed_restore_sec == 60
    assert Config.from_env({"PSI_OOM_SHED_ON_DEMAND": "a.service"}).shed_on_demand == (
        "a.service",
    )


def test_pick_shed_sums_a_units_processes():
    procs = PROCS + [HOMEPAGE, IMMICH_API]
    assert pick_shed(procs, SHED, set()) == ("immich-server.service", 700 * MIB)
    assert pick_shed(procs, SHED, {"immich-server.service"}) == (
        "homepage-dashboard.service",
        120 * MIB,
    )
    assert pick_shed(procs, SHED, set(SHED)) is None
    assert pick_shed(PROCS, (), set()) is None


def test_shed_units_are_stopped_before_any_kill(logged):
    lines, log = logged
    g, calls = shed_guard(log, PROCS + [HOMEPAGE])
    g.on_stall(100.0)
    g.on_stall(110.0)
    assert calls == [
        ("stop", "immich-server.service"),
        ("stop", "homepage-dashboard.service"),
    ]
    assert "stopped immich-server.service (400 MiB" in lines[0]
    g.on_stall(120.0)  # nothing left to shed: the session goes
    assert calls[-1] == ("kill", 20)


def test_unit_still_stopping_holds_off_the_kill(logged):
    lines, log = logged
    g, calls = shed_guard(log, list(PROCS), stuck={"immich-server.service"})
    g.on_stall(100.0)
    g.on_stall(110.0)
    g.on_stall(120.0)
    assert calls == [("stop", "immich-server.service")] * 3
    assert "still stopping" in lines[-1]
    g.on_stall(130.0)  # grace over: kill
    assert calls[-1] == ("kill", 30)


def test_failed_stop_falls_through(logged):
    lines, log = logged
    fail = {("stop", "immich-server.service")}
    g, calls = shed_guard(log, PROCS + [HOMEPAGE], fail=fail)
    g.on_stall(100.0)
    assert calls == [
        ("stop", "immich-server.service"),
        ("stop", "homepage-dashboard.service"),
    ]
    assert g.shed == ["homepage-dashboard.service"]
    assert "stop of immich-server.service failed" in lines[0]
    g.on_stall(110.0)  # a failure lasts one stall: asked again, then the kill
    assert calls[-2:] == [("stop", "immich-server.service"), ("kill", 30)]


def test_process_started_during_the_stall_keeps_the_deadline(logged):
    _, log = logged
    late = PROCS[2]._replace(started=100.1)  # started after on_stall(100) began
    stuck = {"immich-server.service"}
    g, calls = shed_guard(log, [late], stuck=stuck, accepted_after=0.2)
    g.on_stall(100.0)
    g.on_stall(110.0)
    assert calls[-1] == ("stop", "immich-server.service")  # still stopping
    g.on_stall(130.0)  # 30 s after the first request, not 40
    assert calls[-1] == ("kill", 30)


def test_process_started_before_the_request_was_accepted_keeps_the_deadline(logged):
    _, log = logged
    procs = list(PROCS)
    stuck = {"immich-server.service"}
    g, calls = shed_guard(log, procs, stuck=stuck, accepted_after=0.2)
    g.on_stall(100.0)  # snapshot, then stop accepted at 100.2
    procs[2] = PROCS[2]._replace(pid=33, started=100.1)  # old one gone, new in the gap
    g.on_stall(110.0)
    assert calls[-1] == ("stop", "immich-server.service")  # still stopping
    g.on_stall(130.0)
    assert calls[-1] == ("kill", 33)


def test_repeat_stop_moves_the_cutoff_not_the_deadline(logged):
    _, log = logged
    procs = list(PROCS)
    g, calls = shed_guard(log, procs, stuck={"immich-server.service"})
    g.on_stall(100.0)  # accepted at 100
    procs.append(PROCS[2]._replace(pid=34, started=105.0))
    g.on_stall(110.0)  # repeat accepted at 110
    procs[:] = [p for p in procs if p.pid != 30]  # the first one exits
    g.on_stall(120.0)
    assert calls[-1] == ("stop", "immich-server.service")  # still stopping
    g.on_stall(130.0)
    assert calls[-1] == ("kill", 34)


def test_socket_wake_is_stopped_again(logged):
    _, log = logged
    procs = list(PROCS)
    g, calls = shed_guard(log, procs)
    g.on_stall(100.0)
    procs.append(PROCS[2]._replace(pid=32, started=200.0))  # woken by its socket
    g.on_stall(300.0)
    assert calls == [("stop", "immich-server.service")] * 2
    assert g.shed == ["immich-server.service"]


def test_freeze_comes_before_shedding(logged):
    _, log = logged
    calls = []
    g, kills, cg = guard(log, busy=True, calls=calls, shed=SHED)
    g.on_stall(100.0)
    assert (calls, cg.writes) == ([], [True])
    g.on_stall(110.0)
    assert calls == [("stop", "immich-server.service")]


def test_shed_units_restored_one_by_one_after_quiet(logged):
    lines, log = logged
    g, calls = shed_guard(log, PROCS + [HOMEPAGE], shed_restore_sec=900)
    g.on_stall(100.0)
    g.on_stall(110.0)
    calls.clear()
    g.on_quiet(1000.0)
    assert calls == []  # 890 s quiet
    g.on_quiet(1010.0)
    assert calls == [("start", "homepage-dashboard.service")]
    g.on_quiet(1015.0)  # cooldown between starts
    assert len(calls) == 1
    g.on_quiet(1020.0)
    assert calls[-1] == ("start", "immich-server.service")
    assert (g.shed, g.stop_at) == ([], {})
    assert "started immich-server.service again" in lines[-1]


def test_failed_start_retried_then_given_up(logged):
    lines, log = logged
    fail = {("start", "immich-server.service")}
    g, calls = shed_guard(log, list(PROCS), fail=fail)
    g.on_stall(100.0)
    g.restore_all()
    assert calls.count(("start", "immich-server.service")) == 3
    assert g.shed == []
    assert "giving up" in lines[-1]
    assert "started" not in lines[-1]


def test_dry_run_never_stops(logged):
    lines, log = logged
    calls = []
    g, kills, _ = guard(log, calls=calls, shed=SHED, dry_run=True)
    g.on_stall(100.0)
    assert (calls, kills, g.shed) == ([], [], [])
    assert "would stop immich-server.service" in lines[0]


def test_restore_that_brings_the_stall_back_doubles_the_delay(logged):
    lines, log = logged
    procs = list(PROCS)
    g, calls = shed_guard(log, procs, shed_restore_sec=900)
    g.on_stall(100.0)
    g.on_quiet(1000.0)
    assert calls[-1] == ("start", "immich-server.service")
    procs[:] = list(PROCS)  # back up, and the stall returns 3 min later
    g.on_stall(1180.0)
    assert g.backoff == {"immich-server.service": 2}
    calls.clear()
    g.on_quiet(1180.0 + 900)
    assert calls == []  # now 1800 s
    g.on_quiet(1180.0 + 1800)
    assert calls == [("start", "immich-server.service")]


def test_backoff_resets_after_a_long_quiet_restore(logged):
    _, log = logged
    procs = list(PROCS)
    g, calls = shed_guard(log, procs, shed_restore_sec=900)
    g.backoff["immich-server.service"] = 4
    g.restored["immich-server.service"] = 0.0
    g.on_stall(5000.0)  # restored long ago: not its fault
    assert g.backoff == {}


def test_backoff_is_capped(logged):
    _, log = logged
    g, _ = shed_guard(log, list(PROCS), shed_restore_sec=900)
    g.backoff["immich-server.service"] = 8
    g.restored["immich-server.service"] = 50.0
    g.on_stall(100.0)
    assert g.backoff["immich-server.service"] == 8


def test_on_demand_unit_is_left_to_its_socket(logged):
    lines, log = logged
    g, calls = shed_guard(log, list(PROCS), shed_on_demand=("immich-server.service",))
    g.on_stall(100.0)
    calls.clear()
    g.on_quiet(1010.0)
    assert calls == []
    assert (g.shed, g.stop_at) == ([], {})
    assert "left to its socket" in lines[-1]


def test_parse_status_counts_swap_at_zram_ratio():
    swapped = "Name:\thermes\nRssAnon:\t 100 kB\nVmSwap:\t 800 kB\n"
    resident = "Name:\thass\nRssAnon:\t 400 kB\nVmSwap:\t 0 kB\n"
    assert parse_status(swapped)[1] < parse_status(resident)[1]


QUIET = (
    "some avg10=2.00 avg60=1.00 avg300=1.00 total=1\n"
    "full avg10=1.50 avg60=1.00 avg300=1.00 total=1\n"
)


def test_some_avg10():
    assert some_avg10(PRESSURE) == 61.2
    assert some_avg10("") is None


def test_top_units_sums_a_units_processes():
    procs = PROCS[:3] + [Proc(21, "node", 800, 200 * MIB, "t3code.service", 0.0)]
    assert (
        top_units(procs, 2)
        == "immich-server.service 400 MiB, t3code.service 290 MiB (2)"
    )
    unitless = [Proc(5, "kworker-ish", 0, 3 * MIB, "-", 0.0)]
    assert top_units(unitless) == "kworker-ish 3 MiB"


def snapshot_guard(logged, pressure, **cfg):
    _, log = logged
    text = [pressure]
    g, _, _ = guard(log, **cfg)
    g.read = lambda: text[0]
    return g, text


def test_snapshot_every_minute_when_quiet(logged):
    lines, _ = logged
    g, _ = snapshot_guard(logged, QUIET)
    for t in (0.0, 10.0, 50.0, 60.0, 70.0):
        g.snapshot(t)
    assert len(lines) == 2
    assert lines[0].startswith("pressure some avg10=2.0 full avg10=1.5; largest: ")
    assert "immich-server.service 400 MiB" in lines[0]


def test_snapshot_every_ten_seconds_under_pressure(logged):
    lines, _ = logged
    g, text = snapshot_guard(logged, QUIET)
    g.snapshot(0.0)
    text[0] = PRESSURE
    for t in (5.0, 10.0, 20.0, 25.0):
        g.snapshot(t)
    assert len(lines) == 3


def test_snapshot_off(logged):
    lines, _ = logged
    g, _ = snapshot_guard(logged, PRESSURE, snapshot_sec=0)
    g.snapshot(0.0)
    assert lines == []


def test_kill_names_the_largest_units_and_counts_as_snapshot(logged):
    lines, _ = logged
    g, _ = snapshot_guard(logged, PRESSURE)
    g.on_stall(100.0)
    assert "; largest: sshd.service 900 MiB, immich-server.service 400 MiB" in lines[0]
    g.snapshot(105.0)
    assert len(lines) == 1


# 2026-12-19: a remote build's npm step sat frozen in nix-daemon's cgroup.
BUILD = Proc(70, "npm", 0, 749 * MIB, "nix-daemon.service", 0.0)
PRESSURE_RISING = (
    "some avg10=18.00 avg60=9.00 avg300=4.00 total=1\n"
    "full avg10=16.50 avg60=8.00 avg300=3.00 total=1\n"
)
PRESSURE_LOW = (
    "some avg10=3.00 avg60=2.00 avg300=1.00 total=1\n"
    "full avg10=2.00 avg60=1.00 avg300=1.00 total=1\n"
)


def test_default_trigger_acts_every_five_seconds():
    cfg = Config.from_env({})
    assert cfg.trigger == "full 2000000 5000000\0"
    assert (cfg.cooldown_sec, cfg.freeze_full) == (10, 15.0)
    assert Config.from_env({"PSI_OOM_FREEZE_FULL": "15%"}).freeze_full == 15.0


def test_busy_daemon_is_frozen_early(logged):
    lines, log = logged
    pressure = [PRESSURE_RISING]
    g, kills, cg = guard(log, busy=True, window_ms=5000)
    g.read = lambda: pressure[0]
    g.early_freeze(100.0)
    assert (kills, cg.writes, g.frozen) == ([], [True], True)
    assert "froze nix-daemon early" in lines[0]
    g.on_quiet(105.0)
    assert g.frozen  # still under pressure 5 s ago
    pressure[0] = PRESSURE_LOW
    g.early_freeze(106.0)
    g.on_quiet(111.0)
    assert (cg.writes, g.frozen) == ([True, False], False)


def test_low_pressure_or_idle_daemon_is_not_frozen_early(logged):
    _, log = logged
    g, _, cg = guard(log, busy=True)
    g.read = lambda: PRESSURE_LOW
    g.early_freeze(100.0)
    g, _, cg2 = guard(log, busy=False)
    g.read = lambda: PRESSURE_RISING
    g.early_freeze(100.0)
    assert (cg.writes, cg2.writes) == ([], [])


def test_stall_past_the_freeze_kills_the_frozen_build_first(logged):
    lines, log = logged
    g, kills, _ = guard(
        log,
        procs=[*PROCS, BUILD],
        busy=True,
        shed=("immich-server.service",),
        cgroup="/sys/fs/cgroup/system.slice/nix-daemon.service",
    )
    calls = []
    g.systemctl = lambda *a: calls.append(a) or True
    g.on_stall(100.0)  # freeze
    g.on_stall(110.0)
    assert (kills, calls) == ([70], [])
    assert "killed frozen nix-daemon.service npm (pid 70, 749 MiB" in lines[-1]


def test_early_freeze_gets_a_cooldown_before_its_build_dies(logged):
    _, log = logged
    g, kills, _ = guard(
        log,
        procs=[*PROCS, BUILD],
        busy=True,
        cgroup="/sys/fs/cgroup/system.slice/nix-daemon.service",
    )
    g.read = lambda: PRESSURE_RISING
    g.early_freeze(100.0)
    g.read = lambda: PRESSURE
    g.on_stall(100.4)
    assert kills == []  # the freeze is 0.4 s old: nothing dies yet
    g.on_stall(110.4)
    assert kills == [70]


def test_daemon_and_its_substitution_workers_are_not_killed_frozen(logged):
    _, log = logged
    worker = Proc(71, "nix-daemon", 0, 300 * MIB, "nix-daemon.service", 0.0)
    g, kills, _ = guard(
        log,
        procs=[*PROCS, worker],
        busy=True,
        cgroup="/sys/fs/cgroup/system.slice/nix-daemon.service",
    )
    g.on_stall(100.0)  # freeze
    g.on_stall(110.0)
    assert kills == [30]


def test_early_freeze_is_capped(logged):
    _, log = logged
    g, _, cg = guard(log, busy=True, window_ms=5000)
    g.read = lambda: PRESSURE_RISING  # other services keep it at 16 %
    g.early_freeze(100.0)
    for t in range(105, 225, 5):
        g.early_freeze(float(t))
        g.on_quiet(float(t))
    assert cg.writes == [True, False]  # thawed at 220 - 100 >= 120 s
    g.early_freeze(225.0)
    assert cg.writes == [True, False]  # not again before 220
    g.early_freeze(345.0)
    assert cg.writes == [True, False, True]


def test_dry_run_logs_the_early_freeze(logged):
    lines, log = logged
    g, _, cg = guard(log, busy=True, dry_run=True)
    g.read = lambda: PRESSURE_RISING
    g.early_freeze(100.0)
    g.early_freeze(105.0)
    assert cg.writes == []
    assert len(lines) == 1 and "would freeze nix-daemon early" in lines[0]
