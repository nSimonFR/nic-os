"""games-to-ryot / games-fetch: Steam's log and shortcuts.vdf -> one Ryot play per session."""

import io
import json
import struct
import tarfile

from conftest import FakeOpener, json_reply

from nicos_scripts.connectors import games, games_fetch

SHORTCUT = 2**31 + 5  # a non-Steam appid


def vdf(*entries):
    """shortcuts.vdf bytes for (appid, name) entries."""
    out = b"\0shortcuts\0"
    for i, (appid, name) in enumerate(entries):
        out += b"\0" + str(i).encode() + b"\0"
        out += b"\2appid\0" + struct.pack(
            "<i", struct.unpack("<i", struct.pack("<I", appid))[0]
        )
        out += b"\1AppName\0" + name.encode() + b"\0"
        out += b"\0tags\0\1" + b"0\0" + b"x\0" + b"\x08"
        out += b"\x08"
    return out + b"\x08\x08"


LOG = f"""\
[2026-12-01 10:00:00] Client version: 1
[2026-12-01 10:00:05] AppID {SHORTCUT} adding PID 11 as a tracked process "/usr/bin/flatpak run x"
[2026-12-01 10:00:06] AppID {SHORTCUT} adding PID 12 as a tracked process
[2026-12-01 10:30:05] AppID {SHORTCUT} no longer tracking PID 12, exit code 0
[2026-12-01 10:30:05] Remove {SHORTCUT} from running list
[2026-12-01 11:00:00] AppID 620 adding PID 21 as a tracked process "portal"
[2026-12-01 11:10:00] Remove 620 from running list
[2026-12-01 12:00:00] AppID {SHORTCUT} adding PID 31 as a tracked process
[2026-12-01 12:20:00] SSGL: logged on while running
[2026-12-01 12:25:00] Client version: 2
[2026-12-01 13:00:00] AppID {SHORTCUT} adding PID 41 as a tracked process
"""


def epoch(s, tz="Europe/Paris"):
    return games.parse_sessions(f"[{s}] Client version: 0\n", tz) or None


def test_parse_vdf_names_every_shortcut_by_unsigned_appid():
    names = games.shortcut_names(
        [vdf((SHORTCUT, "Metroid Prime"), (2**32 - 1, "Other"))]
    )
    assert names == {SHORTCUT: "Metroid Prime", 2**32 - 1: "Other"}


def test_a_corrupt_vdf_is_skipped():
    assert games.shortcut_names([b"\x09junk"]) == {}


def test_shortcut_appid_ignores_steams_own_and_unpacks_a_64_bit_game_id():
    assert games.shortcut_appid("620") is None
    assert games.shortcut_appid(str(SHORTCUT)) == SHORTCUT
    assert games.shortcut_appid(str((SHORTCUT << 32) | 0x02000000)) == SHORTCUT


def test_sessions_pair_start_and_end_in_the_hosts_timezone():
    got = games.parse_sessions(LOG, "Europe/Paris")
    # 2026-12-01 10:00:05 Paris = 09:00:05Z
    assert got[0] == {"appid": SHORTCUT, "start": 1796115605, "end": 1796115605 + 1800}


def test_a_second_pid_does_not_restart_a_session_and_steam_games_are_left_out():
    got = games.parse_sessions(LOG, "Europe/Paris")
    assert [s["appid"] for s in got] == [SHORTCUT, SHORTCUT]  # 620 is Steam's


def test_a_steam_restart_ends_the_open_session_at_the_last_line_before_it():
    cut = games.parse_sessions(LOG, "Europe/Paris")[1]
    assert (
        cut["end"] - cut["start"] == 20 * 60
    )  # 12:00 -> 12:20 (line before the restart)


def test_the_deck_log_forms_pair_up():
    # Real Deck lines: the start prints the 64-bit game id, the end the signed 32-bit appid.
    appid = 2409031910
    log = (
        "[2026-11-29 11:43:31] AppID "
        f"{(appid << 32) | 0x02000000} adding PID 1 as a tracked process\n"
        f"[2026-11-29 12:03:31] Remove {appid - 2**32} from running list\n"
    )
    [s] = games.parse_sessions(log, "Europe/Paris")
    assert s["appid"] == appid and s["end"] - s["start"] == 20 * 60


def test_a_restart_cut_session_is_capped():
    log = (
        f"[2026-12-01 10:00:00] AppID {SHORTCUT} adding PID 1 as a tracked process\n"
        "[2026-12-02 06:00:00] SSGL: logged on while running\n"
        "[2026-12-02 06:01:00] Client version: 3\n"
    )
    [s] = games.parse_sessions(log, "Europe/Paris")
    assert s["end"] - s["start"] == games.UNCONFIRMED_CAP_S


def test_a_session_still_open_at_the_end_of_the_log_is_not_reported():
    assert len(games.parse_sessions(LOG, "Europe/Paris")) == 2


def test_names_normalise_marks_accents_and_punctuation():
    assert games.norm("Pokémon™: Emerald!") == "pokemon emerald"


def test_pick_game_takes_the_most_rated_exact_name():
    rows = [
        {"id": 1, "name": "Metroid Prime Remastered", "rating_count": 99},
        {"id": 2, "name": "Metroid Prime", "rating_count": 5},
        {"id": 3, "name": "metroid prime", "rating_count": 50},
    ]
    assert games.pick_game("Metroid Prime", rows) == "3"
    assert games.pick_game("Nope", rows) == ""


def test_payload_is_derived_from_the_session_only():
    s = {
        "host": "deck",
        "appid": 7,
        "start": 1796115605,
        "end": 1796117405,
        "played": 1500,
        "label": "Steam Deck",
    }
    p = games.activity_payload("ent", s)
    assert p["submissionId"] == "game-deck-7-1796115605"
    assert (
        p["submittedAt"]
        == p["entry"]["when"]["finishedOn"]
        == "2026-12-01T09:30:05.000Z"
    )
    assert p["entry"]["timeSpent"] == 25  # awake minutes, not end - start
    assert p["entry"]["consumedOn"] == "Steam Deck"
    assert games.activity_payload("ent", s) == p  # a resend is byte-identical


# ── main ──────────────────────────────────────────────────────────────────────

ENV = {
    "RYOT_API_KEY": "rk",
    "RYOT_URL": "http://ryot",
    "TWITCH_CLIENT_ID": "tc",
    "TWITCH_CLIENT_SECRET": "ts",
}
SAVED = json_reply({"result": {"status": "saved"}})


def inbox(tmp_path):
    d = tmp_path / "inbox" / "deck"
    d.mkdir(parents=True)
    (d / "gameprocess_log.txt").write_text(LOG)
    (d / "shortcuts-1.vdf").write_bytes(vdf((SHORTCUT, "Metroid Prime")))
    (d / "meta.json").write_text(
        json.dumps({"label": "Steam Deck", "tz": "Europe/Paris"})
    )
    return tmp_path / "inbox"


def run(tmp_path, replies):
    op = FakeOpener(replies)
    env = {
        **ENV,
        "GAME_INBOX": str(inbox(tmp_path)),
        "STATE_DIR": str(tmp_path / "state"),
    }
    return games.main(env=env, opener=op, sleep=lambda _: None), op, env


def ryot_replies():
    return [
        json_reply({"access_token": "t"}),
        json_reply([{"id": 70, "name": "Metroid Prime", "rating_count": 3}]),
        json_reply({"data": {"p": {"items": [{"id": "prov"}]}}}),
        json_reply({"data": {"g": {"items": [{"id": "met", "externalId": "70"}]}}}),
        SAVED,
        SAVED,
    ]


def test_main_backfills_every_session_once(tmp_path):
    rc, op, env = run(tmp_path, ryot_replies())
    assert rc == 0
    plays = [r for r in op.requests if r.full_url.endswith("media-activity-log")]
    assert [json.loads(r.data)["payload"]["entry"]["timeSpent"] for r in plays] == [
        30,
        20,
    ]
    state = json.loads((tmp_path / "state" / "games-state.json").read_text())
    assert len(state["sent"]) == 2
    # a second run finds nothing new and calls nobody
    op2 = FakeOpener([])
    assert games.main(env=env, opener=op2, sleep=lambda _: None) == 0
    assert op2.requests == []


def test_an_unmatched_name_is_remembered_and_nothing_is_logged(tmp_path):
    replies = [json_reply({"access_token": "t"}), json_reply([])]
    rc, op, env = run(tmp_path, replies)
    assert rc == 0
    assert json.loads((tmp_path / "state" / "games-igdb-map.json").read_text()) == {
        "metroid prime": ""
    }
    assert not any(r.full_url.endswith("media-activity-log") for r in op.requests)


def test_main_skips_without_igdb_credentials(capsys):
    assert games.main(env={"RYOT_API_KEY": "rk"}) == 0
    assert "skipping" in capsys.readouterr().out


# ── fetch ─────────────────────────────────────────────────────────────────────


def tar_of(files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def test_fetch_keeps_only_the_expected_members():
    blob = tar_of(
        {
            "logs/gameprocess_log.txt": b"x",
            "userdata/42/config/shortcuts.vdf": b"y",
            "userdata/42/config/localconfig.vdf": b"secret",
            "../evil": b"z",
        }
    )
    assert games_fetch.read_members(blob) == {
        "logs/gameprocess_log.txt": b"x",
        "userdata/42/config/shortcuts.vdf": b"y",
    }


def test_fetch_stores_the_inbox_layout_games_reads(tmp_path, monkeypatch):
    blob = tar_of(
        {
            "logs/gameprocess_log.txt": LOG.encode(),
            "userdata/9/config/shortcuts.vdf": vdf((SHORTCUT, "Zelda")),
        }
    )
    monkeypatch.setattr(
        games_fetch,
        "ssh",
        lambda host, cmd, key="": (
            blob if "tar" in cmd else b"/usr/share/zoneinfo/Europe/Paris\n"
        ),
    )
    host = {
        "name": "deck",
        "label": "Steam Deck",
        "target": "deck@x",
        "steam_dir": ".local/share/Steam",
    }
    assert games_fetch.fetch_host(host, str(tmp_path), "")
    sessions = games.read_inbox(str(tmp_path))
    assert {s["name"] for s in sessions} == {"Zelda"}
    assert sessions[0]["label"] == "Steam Deck"


def test_an_unreachable_host_is_skipped(tmp_path, monkeypatch):
    def down(*a, **k):
        raise OSError("no route")

    monkeypatch.setattr(games_fetch, "ssh", down)
    host = {"name": "deck", "target": "deck@x", "steam_dir": ".steam"}
    assert not games_fetch.fetch_host(host, str(tmp_path), "")


def test_a_steam_dir_with_shell_metacharacters_is_refused(tmp_path):
    host = {"name": "deck", "target": "deck@x", "steam_dir": "a; rm -rf /"}
    assert not games_fetch.fetch_host(host, str(tmp_path), "")


NICO, ALFIE = 143164901, 1260533358
LOGON_LINES = (
    "[2026-12-01 09:00:00] [Logging On, 4, 1] [U:1:143164901] Logging on [U:1:143164901]\n"
    "[2026-12-01 09:30:00] [Logging On, 4, 1] [U:1:143164901] Logging on [U:1:143164901]\n"
    "[2026-12-01 11:30:00] [Logging On, 4, 2] [U:1:1260533358] Logging on [U:1:1260533358]\n"
)


def test_merge_logons_keeps_one_line_per_account_change_and_old_history():
    old = "2026-11-30 20:00:00 1260533358\n"
    got = games_fetch.merge_logons(old, LOGON_LINES)
    assert got == (
        "2026-11-30 20:00:00 1260533358\n"
        "2026-12-01 09:00:00 143164901\n"
        "2026-12-01 11:30:00 1260533358\n"
    )


def inbox_with_logons(tmp_path, logons):
    d = tmp_path / "deck"
    d.mkdir()
    (d / "gameprocess_log.txt").write_text(LOG)
    (d / "shortcuts-1.vdf").write_bytes(vdf((SHORTCUT, "Zelda")))
    (d / "meta.json").write_text('{"label": "Steam Deck", "tz": "Europe/Paris"}')
    if logons is not None:
        (d / "logons.txt").write_text(logons)
    return str(tmp_path)


def test_only_the_owners_sessions_are_read(tmp_path):
    # LOG sessions start 10:00 (Nico) and 12:00 (Alfie signed in 11:30)
    inbox = inbox_with_logons(tmp_path, games_fetch.merge_logons("", LOGON_LINES))
    mine = games.read_inbox(inbox, NICO)
    assert [s["start"] for s in mine] == [1796115605]
    assert len(games.read_inbox(inbox)) == 2  # no owner: nothing filtered


def test_a_host_without_logons_is_held_back_and_early_sessions_are_kept(tmp_path):
    assert games.read_inbox(inbox_with_logons(tmp_path, None), NICO) == []
    late = tmp_path / "late"
    late.mkdir()
    inbox = inbox_with_logons(late, "2026-12-02 00:00:00 143164901\n")
    assert len(games.read_inbox(inbox, NICO)) == 2


def test_config_derives_the_account_id_from_steam_id64():
    assert games.Config(steam_id64=str(76561197960265728 + NICO)).owner == NICO
    assert games.Config().owner == 0


POWER_LINES = (
    "[2026-12-01 10:10:00] CCMInterface::OnSystemPowerStateSuspend\n"
    "[2026-12-01 10:10:00] CCMInterface::OnSystemPowerStateSuspend - Disconnecting\n"
    "[2026-12-01 10:25:00] CCMInterface::OnSystemPowerStateResume -- CM interface\n"
)


def test_merge_power_keeps_one_line_per_event_and_old_history():
    old = "2026-11-30 20:00:00 Suspend\n"
    got = games_fetch.merge_power(old, LOGON_LINES + POWER_LINES)
    assert got == (
        "2026-11-30 20:00:00 Suspend\n"
        "2026-12-01 10:10:00 Suspend\n"
        "2026-12-01 10:25:00 Resume\n"
    )
    assert games_fetch.merge_logons("", POWER_LINES) == ""


def test_sleep_is_not_play_time(tmp_path):
    inbox = inbox_with_logons(tmp_path, None)
    assert [s["played"] for s in games.read_inbox(inbox)] == [1800, 1200]
    (tmp_path / "deck" / "power.txt").write_text(
        games_fetch.merge_power("", POWER_LINES)
    )
    first, second = games.read_inbox(inbox)
    assert first["end"] - first["start"] == 1800  # the session keeps its real end
    assert (first["played"], second["played"]) == (900, 1200)


def test_a_suspend_with_no_resume_counts_no_sleep(tmp_path):
    (tmp_path / "power.txt").write_text(
        "2026-12-01 09:00:00 Suspend\n"
        "2026-12-01 10:00:05 Suspend\n"
        "2026-12-01 10:00:15 Resume\n"
        "2026-12-01 11:00:00 Suspend\n"
    )
    [(a, b)] = games.read_sleeps(str(tmp_path / "power.txt"), "Europe/Paris")
    assert (a, b) == (1796115605, 1796115615)
