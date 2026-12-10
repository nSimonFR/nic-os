"""The Paperless units: the Papra import, the config reconcile, and the Proton
label poller that feeds the consume folder."""

import base64
import email
import json
import sqlite3

import pytest

from conftest import FakeOpener, json_reply

from nicos_scripts.paperless import api, import_papra, proton_poll, setup

MS_2018 = 1530489600000  # 2018-07-02T00:00Z


def test_the_modules_have_no_import_time_side_effects():
    # A Config built from an empty env must not raise, open a socket, or touch disk.
    assert import_papra.Config.from_env({}).apply is False
    assert proton_poll.Config.from_env({}).dest == ""


# ── fixture ───────────────────────────────────────────────────────────────────


def papra_db(tmp_path, docs, tags=(), doc_tags=(), dates=None, keys=None):
    """docs: (id, org, name, content, deleted_at). tags: (id, org, name, norm)."""
    path = tmp_path / "papra.sqlite"
    con = sqlite3.connect(str(path))
    con.execute(
        "create table documents (id text primary key, organization_id text, name text,"
        " original_name text, content text, deleted_at integer,"
        " is_deleted integer default 0, original_storage_key text, document_date integer)"
    )
    con.execute(
        "create table tags (id text primary key, created_at integer, updated_at integer,"
        " organization_id text, name text, color text, description text,"
        " normalized_name text)"
    )
    con.execute(
        "create table documents_tags (document_id text, tag_id text,"
        " primary key (document_id, tag_id))"
    )
    for doc_id, org, name, content, deleted in docs:
        con.execute(
            "insert into documents (id, organization_id, name, original_name, content,"
            " deleted_at, original_storage_key, document_date) values (?,?,?,?,?,?,?,?)",
            (
                doc_id,
                org,
                name,
                name,
                content,
                deleted,
                (keys or {}).get(doc_id),
                (dates or {}).get(doc_id),
            ),
        )
    for tid, org, name, norm in tags:
        con.execute(
            "insert into tags values (?,?,?,?,?,?,?,?)",
            (tid, 0, 0, org, name, "#CCCCCC", None, norm),
        )
    for doc_id, tid in doc_tags:
        con.execute("insert into documents_tags values (?,?)", (doc_id, tid))
    con.commit()
    return path, con


class FakePaperless:
    """In-memory stand-in for api.Paperless: named objects per endpoint."""

    def __init__(self, objects=None):
        self.objects = {k: list(v) for k, v in (objects or {}).items()}
        self.uploads = []
        self.patched = []
        self.next_id = 100

    def by_name(self, path):
        return {o["name"]: o for o in self.objects.get(path, [])}

    def post(self, path, payload):
        self.next_id += 1
        obj = {"id": self.next_id, **payload}
        self.objects.setdefault(path, []).append(obj)
        return obj

    def patch(self, path, payload):
        self.patched.append((path, payload))
        return payload

    def ensure(self, endpoint, name, **extra):
        found = self.by_name(endpoint).get(name)
        if found:
            return found["id"]
        return self.post(endpoint, {"name": name, **extra})["id"]

    def upload(self, filename, data, fields):
        self.uploads.append((filename, data, fields))
        return f"task-{len(self.uploads)}"

    def all(self, path):
        return self.objects.get(path, [])


# ── import_papra ──────────────────────────────────────────────────────────────


def test_the_type_tag_picks_the_type_and_identity_documents_are_undated():
    doc = {"tags": ["Abonnement", "Facture", "Facture télécom"]}
    assert import_papra.doc_type(doc) == ("Facture télécom", False)
    assert import_papra.doc_type({"tags": ["Abonnement"]}) == ("Non classé", False)
    assert import_papra.doc_type({"tags": ["Passeport"]}) == ("Passeport", True)


@pytest.mark.parametrize(
    "tags,folder",
    [
        (["Attestation", "Assurance maladie"], "Assurance maladie"),
        (["Streaming"], "Facture"),
        (["Transport", "Achat en ligne"], "Billets"),
        (["Assurance maladie", "Fiche de paie"], "Fiche de paie"),
        ([], "Non classé"),
    ],
)
def test_with_no_rules_the_type_tag_then_a_topic_tag_picks_the_type(tags, folder):
    assert import_papra.doc_type({"name": "x.pdf", "tags": tags})[0] == folder


def test_a_filename_rule_beats_the_tags_and_can_mark_a_type_undated(tmp_path):
    path = tmp_path / "rules.json"
    path.write_text(
        json.dumps(
            {
                "rules": [["^acme_", "Fournisseur"], ["receipt", "Facture"]],
                "undated": ["Fournisseur"],
            }
        )
    )
    rules = import_papra.load_rules(str(path))
    doc = {"name": "ACME_call.pdf", "tags": ["RIB", "Facture"]}
    assert import_papra.doc_type(doc, rules) == ("Fournisseur", True)
    doc = {"name": "shop receipt.pdf", "tags": ["Banque"]}
    assert import_papra.doc_type(doc, rules) == ("Facture", False)


def test_a_missing_rules_file_means_tags_only(tmp_path):
    assert import_papra.load_rules(str(tmp_path / "nope.json")) == import_papra.Rules()
    assert import_papra.load_rules("") == import_papra.Rules()


def test_titles_lose_the_extension_and_the_old_import_suffix():
    assert import_papra.title_of("bill__419.pdf", "d1") == "bill"
    assert import_papra.title_of("La__ Felicita.pdf", "d1") == "La__ Felicita"
    assert import_papra.title_of("  ", "d1") == "d1"


def test_the_date_is_the_utc_day():
    assert import_papra.created_of(MS_2018) == "2018-07-02"
    assert import_papra.created_of(None) is None


def import_fixture(tmp_path):
    path, con = papra_db(
        tmp_path,
        docs=[
            ("d1", "o", "bill__1.pdf", "", None),
            ("d2", "o", "passport.pdf", "", None),
            ("d3", "o", "gone.pdf", "", 123),
            ("d4", "o", "lost.pdf", "", None),
        ],
        tags=[("t1", "o", "Facture", "facture"), ("t2", "o", "Passeport", "passeport")],
        doc_tags=[("d1", "t1"), ("d2", "t2"), ("d3", "t1")],
        dates={"d1": MS_2018},
        keys={"d1": "o/d1.pdf", "d2": "o/d2.pdf", "d4": "o/d4.pdf"},
    )
    con.close()
    blobs = tmp_path / "blobs" / "o"
    blobs.mkdir(parents=True)
    (blobs / "d1.pdf").write_bytes(b"%PDF-1")
    (blobs / "d2.pdf").write_bytes(b"%PDF-2")
    return import_papra.Config(
        papra_db=str(path),
        docs_root=str(tmp_path / "blobs"),
        state=str(tmp_path / "state" / "imported.json"),
        apply=True,
    )


def test_live_documents_are_uploaded_with_their_tags_type_and_date(tmp_path):
    cfg = import_fixture(tmp_path)
    (tmp_path / "state").mkdir()
    client, lines = FakePaperless(), []
    assert import_papra.run(cfg, client, lines.append) == 1  # d4's blob is missing
    tags = client.by_name("/api/tags/")
    types = client.by_name("/api/document_types/")
    undated = client.by_name("/api/storage_paths/")["Sans année"]
    assert tags["Facture"]["matching_algorithm"] == 6
    assert undated["path"] == import_papra.UNDATED_FORMAT
    assert undated["path"].endswith("{% endif %}/{{ title }}")
    by_name = {u[0]: dict(u[2]) for u in client.uploads}
    assert sorted(by_name) == ["bill__1.pdf", "passport.pdf"]  # d3 is deleted
    bill = by_name["bill__1.pdf"]
    assert bill["title"] == "bill" and bill["created"] == "2018-07-02"
    bill_tags = [v for k, v in client.uploads[0][2] if k == "tags"]
    assert bill_tags == [tags["Facture"]["id"], tags["no-ai"]["id"]]
    assert tags["no-ai"]["matching_algorithm"] == 0
    assert bill["document_type"] == types["Facture"]["id"]
    assert bill["storage_path"] is None
    assert by_name["passport.pdf"]["storage_path"] == undated["id"]
    assert json.loads((tmp_path / "state" / "imported.json").read_text()) == {
        "d1": {"task": "task-1", "ok": False},
        "d2": {"task": "task-2", "ok": False},
        "d4": {"task": None, "ok": True, "missing": "o/d4.pdf"},
    }
    assert any("d4" in line and "missing" in line for line in lines)
    assert not (tmp_path / "state" / "complete").exists()


def tasks(**status):
    started = {"date_started": "2026-12-09T08:00:00Z"}
    return {
        import_papra.TASKS: [
            {"task_id": t, "status": st, **started, "result_data": None}
            for t, st in status.items()
        ]
    }


NOW = import_papra.datetime.datetime(2026, 12, 9, 10, tzinfo=import_papra.datetime.UTC)


def test_a_second_run_waits_for_tasks_still_running(tmp_path):
    cfg = import_fixture(tmp_path)
    (tmp_path / "state").mkdir()
    import_papra.run(cfg, FakePaperless(), lambda _m: None)
    client = FakePaperless(tasks(**{"task-1": "started", "task-2": "pending"}))
    assert import_papra.run(cfg, client, lambda _m: None, now=NOW) == 0
    assert client.uploads == []
    assert not (tmp_path / "state" / "complete").exists()


def test_lost_failed_and_stuck_uploads_go_again_and_success_completes(tmp_path):
    cfg = import_fixture(tmp_path)
    (tmp_path / "state").mkdir()
    import_papra.run(cfg, FakePaperless(), lambda _m: None)
    late = NOW + import_papra.datetime.timedelta(hours=13)
    client = FakePaperless(tasks(**{"task-1": "started"}))  # task-2 vanished
    import_papra.run(cfg, client, lambda _m: None, now=late)
    assert sorted(u[0] for u in client.uploads) == ["bill__1.pdf", "passport.pdf"]

    client = FakePaperless(tasks(**{"task-1": "success", "task-2": "failure"}))
    client.objects[import_papra.TASKS][1]["result_data"] = {
        "error": "Not consuming passport.pdf: It is a duplicate of passport (#7)."
    }
    assert import_papra.run(cfg, client, lambda _m: None, now=NOW) == 0
    assert client.uploads == []
    assert (tmp_path / "state" / "complete").exists()


def test_a_failed_consume_is_uploaded_again(tmp_path):
    cfg = import_fixture(tmp_path)
    (tmp_path / "state").mkdir()
    import_papra.run(cfg, FakePaperless(), lambda _m: None)
    client = FakePaperless(tasks(**{"task-1": "failure", "task-2": "success"}))
    import_papra.run(cfg, client, lambda _m: None, now=NOW)
    assert [u[0] for u in client.uploads] == ["bill__1.pdf"]


def test_legacy_state_entries_are_bare_task_ids(tmp_path):
    cfg = import_fixture(tmp_path)
    (tmp_path / "state").mkdir()
    (tmp_path / "state" / "imported.json").write_text(
        json.dumps({"d1": "task-1", "d2": "task-2", "d4": "x"})
    )
    client = FakePaperless(
        tasks(**{"task-1": "success", "task-2": "success", "x": "success"})
    )
    assert import_papra.run(cfg, client, lambda _m: None, now=NOW) == 0
    assert (tmp_path / "state" / "complete").exists()


def test_a_dry_run_uploads_nothing(tmp_path):
    cfg = import_fixture(tmp_path)
    dry = import_papra.Config(**{**cfg.__dict__, "apply": False})
    client = FakePaperless()
    assert import_papra.run(dry, client, lambda _m: None) == 0
    assert client.uploads == [] and client.objects == {}


def test_main_is_a_no_op_once_papra_is_gone(tmp_path):
    env = {"PAPRA_DB": str(tmp_path / "nope.sqlite")}
    assert import_papra.main(env=env, client=FakePaperless(), log=lambda _m: None) == 0


def test_the_client_follows_pages_and_authenticates():
    opener = FakeOpener(
        [
            json_reply(
                {
                    "results": [{"id": 1, "name": "a"}],
                    "next": "http://p/api/tags/?page=2",
                }
            ),
            json_reply({"results": [{"id": 2, "name": "b"}], "next": None}),
        ]
    )
    client = api.Paperless("http://p/", "me", "pw", opener=opener)
    assert sorted(client.by_name("/api/tags/")) == ["a", "b"]
    assert opener.requests[0].full_url == "http://p/api/tags/?page_size=100"
    assert opener.requests[1].full_url == "http://p/api/tags/?page=2"
    assert opener.requests[0].get_header("Authorization") == "Basic bWU6cHc="


def test_an_upload_repeats_the_tags_and_skips_empty_fields():
    body, ctype = api.multipart(
        [("title", "x"), ("tags", 1), ("tags", 2), ("storage_path", None)],
        "facture é.pdf",
        b"%PDF",
    )
    text = body.decode()
    assert text.count('name="tags"') == 2
    assert "storage_path" not in text
    assert "filename*=UTF-8''facture%20%C3%A9.pdf" in text
    assert ctype.startswith("multipart/form-data; boundary=")


# ── setup ─────────────────────────────────────────────────────────────────────


def test_mail_accounts_rules_and_the_ai_workflow_are_created(tmp_path):
    pw = tmp_path / "pw"
    pw.write_text("app-password\n")
    mail = {
        "accounts": [
            {
                "name": "gmail",
                "imap_server": "imap.example.com",
                "imap_port": 993,
                "imap_security": 2,
                "username": "me@example.com",
                "password_file": str(pw),
            }
        ],
        "rules": [
            {"account": "gmail", "name": "Shop", "filter_from": "shop.example"},
            {"account": "gmail", "name": "Telco", "document_type": "Facture télécom"},
            {"account": "gmail", "name": "Misc", "document_type": None},
        ],
    }
    client = FakePaperless()
    looked_up = []
    find = lambda acc: looked_up.append(acc["password"]) or "[Gmail]/Tous les messages"
    assert setup.reconcile(client, mail, lambda _m: None, find_folder=find) == 0
    assert looked_up == ["app-password"]
    account = client.by_name("/api/mail_accounts/")["gmail"]
    assert account["password"] == "app-password"
    rule = client.by_name("/api/mail_rules/")["Shop"]
    assert rule["account"] == account["id"]
    assert rule["filter_from"] == "shop.example" and rule["action"] == 5
    assert rule["folder"] == "[Gmail]/Tous les messages"
    types = client.by_name("/api/document_types/")
    assert rule["assign_document_type"] == types["Facture"]["id"]
    assert "document_type" not in rule
    rules = client.by_name("/api/mail_rules/")
    assert rules["Telco"]["assign_document_type"] == types["Facture télécom"]["id"]
    assert rules["Misc"]["assign_document_type"] is None
    flow = client.by_name("/api/workflows/")[setup.AI_WORKFLOW]
    no_ai = client.by_name("/api/tags/")["no-ai"]["id"]
    assert flow["triggers"] == [{"type": 2, "filter_has_not_tags": [no_ai]}]
    assert flow["actions"][0]["ai_create_missing"] is False
    assert "created" not in flow["actions"][0]["ai_suggestion_fields"]


def test_existing_objects_are_patched_and_the_workflow_left_alone(tmp_path):
    pw = tmp_path / "pw"
    pw.write_text("new")
    flow = {
        "id": 3,
        "name": setup.AI_WORKFLOW,
        "triggers": [{"type": 2, "filter_has_not_tags": [7]}],
        "actions": [{"type": 8, "ai_suggestion_fields": list(setup.AI_FIELDS)}],
    }
    client = FakePaperless(
        {
            "/api/mail_accounts/": [{"id": 1, "name": "gmail"}],
            "/api/mail_rules/": [{"id": 2, "name": "Shop"}],
            "/api/tags/": [{"id": 7, "name": "no-ai"}],
            "/api/workflows/": [flow],
        }
    )
    mail = {
        "accounts": [{"name": "gmail", "password_file": str(pw)}],
        "rules": [{"account": "gmail", "name": "Shop", "filter_from": "x"}],
    }

    def broken(_acc):
        raise OSError("imap down")

    setup.reconcile(client, mail, lambda _m: None, find_folder=broken)
    assert client.patched[1][1]["folder"] == "INBOX"
    assert [p for p, _ in client.patched] == [
        "/api/mail_accounts/1/",
        "/api/mail_rules/2/",
    ]
    assert client.patched[1][1]["account"] == 1
    assert len(client.objects["/api/workflows/"]) == 1


def test_a_workflow_without_the_no_ai_filter_is_rewritten():
    old = {
        "id": 3,
        "name": setup.AI_WORKFLOW,
        "triggers": [{"type": 2, "sources": [1]}],
    }
    client = FakePaperless({"/api/workflows/": [old]})
    setup.reconcile(client, {}, lambda _m: None)
    no_ai = client.by_name("/api/tags/")["no-ai"]["id"]
    ((path, payload),) = client.patched
    assert path == "/api/workflows/3/"
    assert payload["triggers"] == [{"type": 2, "filter_has_not_tags": [no_ai]}]
    assert payload["enabled"] is True


def test_a_workflow_still_asking_for_the_date_is_rewritten():
    old = {
        "id": 3,
        "name": setup.AI_WORKFLOW,
        "triggers": [{"type": 2, "filter_has_not_tags": [7]}],
        "actions": [{"type": 8, "ai_suggestion_fields": setup.AI_FIELDS + ["created"]}],
    }
    client = FakePaperless(
        {"/api/tags/": [{"id": 7, "name": "no-ai"}], "/api/workflows/": [old]}
    )
    setup.reconcile(client, {}, lambda _m: None)
    ((path, payload),) = client.patched
    assert payload["actions"][0]["ai_suggestion_fields"] == setup.AI_FIELDS


def test_the_all_mail_folder_is_found_by_its_special_use_flag():
    lines = [
        b'(\\HasNoChildren) "/" "INBOX"',
        b'(\\HasChildren \\Noselect) "/" "[Gmail]"',
        b'(\\All \\HasNoChildren) "/" "[Gmail]/Tous les messages"',
        b'(\\HasNoChildren \\Trash) "/" "[Gmail]/Corbeille"',
    ]
    assert setup.parse_all_folder(lines) == "[Gmail]/Tous les messages"
    assert setup.parse_all_folder(lines[:1]) == "INBOX"
    assert setup.parse_all_folder(
        [b'(\\All) "/" "[Gmail]/Tous les &AOk-l&AOk-ments &- co"']
    ) == ("[Gmail]/Tous les éléments & co")


# ── proton_poll ───────────────────────────────────────────────────────────────


@pytest.mark.parametrize(
    ("ct", "fn", "disp", "size", "expected"),
    [
        ("application/pdf", "bill.pdf", "attachment", 100, True),
        ("application/octet-stream", "bill.pdf", "inline", 100, True),  # ext wins
        ("text/calendar", "invite.ics", "attachment", 100000, False),
        (
            "application/pdf",
            "invite.ics",
            "attachment",
            100000,
            False,
        ),  # .ics always out
        ("image/png", "scan.png", "attachment", 50000, True),
        ("image/png", "logo.png", "attachment", 1000, False),  # below the size floor
        ("image/png", "logo.png", "inline", 50000, False),  # inline, not an attachment
        ("text/html", "body.html", "attachment", 50000, False),
        ("", None, None, 0, False),
    ],
)
def test_only_document_like_attachments_are_taken(ct, fn, disp, size, expected):
    assert proton_poll.is_doc(ct, fn, disp, size) is expected


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("bill.pdf", "bill.pdf"),
        ("../../etc/passwd", "passwd"),
        ("/absolute/path.pdf", "path.pdf"),
        ("facture; rm -rf.pdf", "facture_ rm -rf.pdf"),
        ("é@#$.pdf", "____.pdf"),
        (None, "attachment"),
        ("", "attachment"),
    ],
)
def test_attachment_filenames_are_sanitised(raw, expected):
    # This name comes from an email header — i.e. from anyone who can mail you.
    assert proton_poll.safe(raw) == expected


def test_a_colliding_filename_gets_a_suffix():
    taken = {"/d/bill.pdf", "/d/bill-1.pdf"}
    assert (
        proton_poll.unique_dest("/d/bill.pdf", exists=taken.__contains__)
        == "/d/bill-2.pdf"
    )
    assert (
        proton_poll.unique_dest("/d/new.pdf", exists=taken.__contains__) == "/d/new.pdf"
    )


def test_an_attachment_lands_via_a_temporary_name(tmp_path):
    # Paperless' consumer must never see a partially-written file.
    seen = []
    cfg = proton_poll.Config(dest=str(tmp_path))
    dest = proton_poll.save_attachment(
        cfg.dest, b"%PDF-1.7", "bill.pdf", chown=seen.append
    )
    assert dest == str(tmp_path / "bill.pdf")
    assert (tmp_path / "bill.pdf").read_bytes() == b"%PDF-1.7"
    assert not (tmp_path / "bill.pdf.incoming").exists()
    assert seen == [str(tmp_path / "bill.pdf.incoming"), str(tmp_path / "bill.pdf")]


def make_message(message_id, parts):
    """parts: (content_type, filename, disposition, payload)."""
    lines = [
        "From: sender@example.com",
        f"Message-ID: {message_id}",
        "MIME-Version: 1.0",
        'Content-Type: multipart/mixed; boundary="BOUND"',
        "",
    ]
    for ct, fn, disp, payload in parts:
        lines += [
            "--BOUND",
            f"Content-Type: {ct}" + (f'; name="{fn}"' if fn else ""),
            f"Content-Disposition: {disp}" + (f'; filename="{fn}"' if fn else ""),
            "Content-Transfer-Encoding: base64",
            "",
            base64.b64encode(payload).decode(),
        ]
    lines.append("--BOUND--")
    return email.message_from_string("\r\n".join(lines))


class FakeImap:
    def __init__(self, messages, select_ok=True):
        self.messages = messages
        self.select_ok = select_ok
        self.searched = None
        self.selected = None
        self.logged_out = False

    def select(self, mbox, readonly=False):
        self.selected = (mbox, readonly)
        return ("OK" if self.select_ok else "NO"), [b""]

    def search(self, charset, *criteria):
        self.searched = criteria
        return "OK", [
            b" ".join(str(i).encode() for i in range(1, len(self.messages) + 1))
        ]

    def fetch(self, num, spec):
        msg = self.messages[int(num) - 1]
        return "OK", [(b"1 (RFC822 {})", msg.as_bytes())]

    def logout(self):
        self.logged_out = True


def test_a_labelled_message_drops_its_documents(tmp_path):
    msg = make_message(
        "<m1@x>",
        [
            ("application/pdf", "bill.pdf", "attachment", b"%PDF-1.7"),
            ("text/calendar", "invite.ics", "attachment", b"BEGIN:VCALENDAR"),
            ("image/png", "logo.png", "attachment", b"x" * 100),
        ],
    )
    dest = tmp_path / "ingest"
    dest.mkdir()
    cfg = proton_poll.Config(
        dest=str(dest), state_dir=str(tmp_path), mailbox="All Mail"
    )
    imap = FakeImap([msg])
    saved, newseen = proton_poll.poll(
        cfg, imap, log=lambda _m: None, chown=lambda _p: None
    )
    assert saved == 1  # the .ics and the tiny logo are not documents
    assert [p.name for p in dest.iterdir()] == ["bill.pdf"]
    assert newseen == ["<m1@x>"]
    # A mailbox name with a space must be quoted, and never opened for writing.
    assert imap.selected == ('"All Mail"', True)
    assert imap.searched == ("KEYWORD", "documents")


def test_an_already_seen_message_is_not_reprocessed(tmp_path):
    msg = make_message(
        "<m1@x>", [("application/pdf", "bill.pdf", "attachment", b"%PDF")]
    )
    dest = tmp_path / "ingest"
    dest.mkdir()
    (tmp_path / "seen").write_text("<m1@x>\n")
    cfg = proton_poll.Config(dest=str(dest), state_dir=str(tmp_path))
    saved, newseen = proton_poll.poll(
        cfg, FakeImap([msg]), log=lambda _m: None, chown=lambda _p: None
    )
    assert (saved, newseen) == (0, [])
    assert list(dest.iterdir()) == []


def test_a_message_with_no_documents_is_still_recorded(tmp_path):
    # Otherwise every poll re-scans and re-fetches it forever.
    msg = make_message("<m2@x>", [("text/calendar", "i.ics", "attachment", b"BEGIN")])
    dest = tmp_path / "ingest"
    dest.mkdir()
    cfg = proton_poll.Config(dest=str(dest), state_dir=str(tmp_path))
    saved, newseen = proton_poll.poll(
        cfg, FakeImap([msg]), log=lambda _m: None, chown=lambda _p: None
    )
    assert (saved, newseen) == (0, ["<m2@x>"])


def test_an_unselectable_mailbox_is_an_error_not_an_empty_run(tmp_path):
    cfg = proton_poll.Config(dest=str(tmp_path), state_dir=str(tmp_path))
    with pytest.raises(RuntimeError, match="cannot select"):
        proton_poll.poll(cfg, FakeImap([], select_ok=False))


def test_main_refuses_to_run_without_a_destination(capsys):
    assert proton_poll.main(env={}) == 1
    assert "PAPERLESS_PROTON_DEST" in capsys.readouterr().err


def test_main_appends_to_the_seen_file_and_logs_out(tmp_path):
    msg = make_message("<m3@x>", [("application/pdf", "b.pdf", "attachment", b"%PDF")])
    dest = tmp_path / "ingest"
    (tmp_path / "seen").write_text("<old@x>\n")
    imap = FakeImap([msg])
    env = {
        "PAPERLESS_PROTON_DEST": str(dest),
        "PAPERLESS_PROTON_STATE_DIR": str(tmp_path),
    }
    assert proton_poll.main(env=env, imap=imap) == 0
    assert (tmp_path / "seen").read_text() == "<old@x>\n<m3@x>\n"
    assert imap.logged_out is True


def test_client_retries_a_dropped_connection_on_patch_only():
    import http.client

    from conftest import FakeResponse

    calls = []

    def flaky(req, timeout):
        calls.append(req.get_method())
        if len(calls) == 1:
            raise http.client.RemoteDisconnected("closed")
        return FakeResponse(b'{"ok": 1}')

    client = api.Paperless("http://p", "u", "pw", opener=flaky, sleep=lambda s: None)
    assert client.patch("/api/documents/1/", {}) == {"ok": 1}
    assert calls == ["PATCH", "PATCH"]

    calls.clear()
    with pytest.raises(http.client.RemoteDisconnected):
        client.post("/api/tags/", {})
    assert calls == ["POST"]
