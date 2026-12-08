#!/usr/bin/env python3
"""
aperture-config-sync: push Aperture's config, with the gate's live model list.

Aperture only routes model ids its provider config names, while tiny-llm-gate
discovers upstream models at runtime and Anthropic ships new Claude ids. On a
timer, this merges the gate's /v1/models into `rpi5-gate` and Anthropic's
/v1/models into `rpi5-gate-anthropic` of the Nix-built base config, and PUTs
the result only when it differs from what Aperture holds.

Aperture's PUT takes the current `hash` (optimistic concurrency). If either
list cannot be read, Aperture is left untouched rather than shrunk. Writes
only with APERTURE_APPLY=1.

Before a push, every sleepy connector (`send_caller_identity`) is MCP-initialized
until it answers: Aperture re-lists connectors on a config change, and one whose
backend is still cold comes back with no tools until the next change.

Aperture hides stored secrets, so a rotated one cannot be seen in its config:
APERTURE_SYNC_STATE keeps a SHA-256 of the secrets last pushed, and a change in
it forces a push. APERTURE_MCP_REVISION (the local MCP servers' command lines)
goes into each sleepy connector's description, so a new server version or flag
changes the config and Aperture re-lists it. It is left empty while a sleepy
connector did not answer the
wake, so the next run pushes again. Deleting that file forces the next push.

A model list that only shrank does not push: the gate's list flapped between 29
and 33 ids, and each push woke every sleepy backend twice (once here, once when
Aperture re-listed). The shorter list goes out with the next real change.

That retry backs off: `<state>.retry` keeps the unready URLs, the secrets
digest and a streak, and while the config differs from Aperture's only by
those `pending` marks, a retry waits 10 min, then 20, 40, ... up to 6 h. Every
push wakes every sleepy backend: a broken Mail MCP (never ready) made it push
132 times in 48 h, each time starting ~15 services on a 4 GB Pi (2026-12-04).

A connector whose `auth.secret` is `env:NAME` gets that variable's value, named
in APERTURE_CONNECTOR_SECRETS, or else the systemd credential of that name
(raw single-value agenix files); one with neither is left out rather than
pushed with an empty token.

Env: APERTURE_URL, APERTURE_BASE_CONFIG, GATE_MODELS_URL, APERTURE_PROVIDER,
ANTHROPIC_TOKEN_FILE, ANTHROPIC_PROVIDER, STORJ_S3_ACCESS_KEY,
STORJ_S3_ACCESS_SECRET, APERTURE_CONNECTOR_SECRETS (+ the variables it names),
APERTURE_APPLY.
"""

import hashlib
import http.client
import json
import os
import socket
import sys
import threading
import time
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

from ..httpjson import get_json, http_json
from ..logs import logger
from ..secrets import env_str, read_secret

log = logger("aperture-config-sync", lambda: sys.stderr)


@dataclass(frozen=True)
class Config:
    aperture_url: str = ""
    base_config: str = ""
    gate_models_url: str = "http://127.0.0.1:4001/v1/models"
    provider: str = "rpi5-gate"
    anthropic_token_file: str = ""
    anthropic_provider: str = "rpi5-gate-anthropic"
    anthropic_models_url: str = "https://api.anthropic.com/v1/models?limit=1000"
    s3_key: str = ""
    s3_secret: str = ""
    connector_secrets: dict = field(default_factory=dict)
    apply: bool = False
    state_file: str = ""
    servers_revision: str = ""

    @classmethod
    def from_env(cls, env=None):
        return cls(
            aperture_url=env_str("APERTURE_URL", "", env).rstrip("/"),
            base_config=env_str("APERTURE_BASE_CONFIG", "", env),
            gate_models_url=env_str("GATE_MODELS_URL", cls.gate_models_url, env),
            provider=env_str("APERTURE_PROVIDER", cls.provider, env),
            anthropic_token_file=env_str("ANTHROPIC_TOKEN_FILE", "", env),
            anthropic_provider=env_str(
                "ANTHROPIC_PROVIDER", cls.anthropic_provider, env
            ),
            s3_key=env_str("STORJ_S3_ACCESS_KEY", "", env),
            s3_secret=env_str("STORJ_S3_ACCESS_SECRET", "", env),
            connector_secrets={
                name: connector_secret(name, env)
                for name in env_str("APERTURE_CONNECTOR_SECRETS", "", env).split()
            },
            apply=env_str("APERTURE_APPLY", "", env) == "1",
            state_file=env_str("APERTURE_SYNC_STATE", "", env),
            servers_revision=env_str("APERTURE_MCP_REVISION", "", env),
        )


def connector_secret(name, env=None):
    """`$name`, else `$CREDENTIALS_DIRECTORY/<name>`, else ""."""
    value = env_str(name, "", env)
    creds = env_str("CREDENTIALS_DIRECTORY", "", env)
    if not value and creds and (path := Path(creds) / name).is_file():
        value = read_secret(path)
    return value


def gate_ids(body):
    """Model ids from the gate's /v1/models, minus `vendor/name` slugs.

    A slug names the same model as its bare id, and Aperture matches ids by
    suffix, so listing both only adds ambiguity.
    """
    return {m["id"] for m in body.get("data", []) if m.get("id") and "/" not in m["id"]}


def claude_ids(cfg, opener=None):
    """Anthropic's model ids, read with the Claude Code OAuth token. Empty set
    when no token file is configured."""
    if not cfg.anthropic_token_file:
        return set()
    token = read_secret(cfg.anthropic_token_file)
    body = get_json(
        cfg.anthropic_models_url,
        headers={"Authorization": f"Bearer {token}", "anthropic-version": "2023-06-01"},
        timeout=15,
        opener=opener,
    )
    return {m["id"] for m in body.get("data", []) if m.get("id")}


def desired(base, ids, cfg, claude=frozenset()):
    config = json.loads(json.dumps(base))
    for name, extra in ((cfg.provider, ids), (cfg.anthropic_provider, claude)):
        prov = config["providers"].get(name)
        if prov is not None and extra:
            prov["models"] = sorted(set(prov.get("models", [])) | set(extra))
    s3 = config.get("exporters", {}).get("s3")
    if s3 is not None:
        s3["access_key_id"] = cfg.s3_key
        s3["access_secret"] = cfg.s3_secret
    servers = config.get("connectors", {}).get("servers", {})
    for cid in missing_secrets(base, cfg):
        servers.pop(cid)
    for server in servers.values():
        auth = server.get("auth") or {}
        ref = auth.get("secret", "")
        if ref.startswith("env:"):
            auth["secret"] = cfg.connector_secrets[ref[4:]]
        # Aperture re-lists a sleepy connector only when its config changes (an
        # identical PUT keeps the old tool list), so the local MCP servers'
        # revision goes into each sleepy connector's description.
        if server.get("send_caller_identity") and cfg.servers_revision:
            server["description"] = f"rev {cfg.servers_revision[:16]}"
    return config


def missing_secrets(base, cfg):
    """Connector ids whose `env:` secret has no value."""
    servers = base.get("connectors", {}).get("servers", {})
    return sorted(
        cid
        for cid, server in servers.items()
        if (ref := (server.get("auth") or {}).get("secret", "")).startswith("env:")
        and not cfg.connector_secrets.get(ref[4:])
    )


def comparable(config):
    """Drop what Aperture rewrites on store: provider apikeys, connector tokens
    and the S3 secret become `keyid:…` references, and a connector gains
    `provider: "Custom"`. Model order carries no meaning either. So a rotated
    secret alone does not trigger a push."""
    if not isinstance(config, dict):
        return config
    out = json.loads(json.dumps(config))
    for prov in out.get("providers", {}).values():
        prov.pop("apikey", None)
        prov["models"] = sorted(prov.get("models", []))
    out.get("exporters", {}).get("s3", {}).pop("access_secret", None)
    for server in out.get("connectors", {}).get("servers", {}).values():
        (server.get("auth") or {}).pop("secret", None)
        if server.get("provider") == "Custom":
            server.pop("provider")
    return out


def only_shrunk(have, want, providers):
    """True when Aperture's config equals the wanted one except that some of
    `providers` list extra models in Aperture's."""
    if not isinstance(have, dict):
        return False
    held, wanted = comparable(have), comparable(want)
    for name in providers:
        h = held.get("providers", {}).get(name)
        w = wanted.get("providers", {}).get(name)
        if h is None or w is None:
            continue
        if not set(w["models"]) <= set(h["models"]):
            return False
        w["models"] = h["models"]
    return held == wanted


def secrets_digest(config):
    """SHA-256 over every secret `comparable` drops, so it never leaves this host."""
    found = [
        (f"provider:{k}", p.get("apikey", ""))
        for k, p in config.get("providers", {}).items()
    ]
    found.append(
        ("s3", config.get("exporters", {}).get("s3", {}).get("access_secret", ""))
    )
    found += [
        (f"connector:{k}", (s.get("auth") or {}).get("secret", ""))
        for k, s in config.get("connectors", {}).get("servers", {}).items()
    ]
    return hashlib.sha256(json.dumps(sorted(found)).encode()).hexdigest()


def pushed_digest(cfg):
    try:
        return Path(cfg.state_file).read_text().strip() if cfg.state_file else ""
    except OSError:
        return ""


def record_digest(cfg, digest):
    if not cfg.state_file:
        return
    tmp = Path(f"{cfg.state_file}.tmp")
    tmp.write_text(digest + "\n")
    os.replace(tmp, cfg.state_file)


RETRY_BASE_SEC = 600
RETRY_MAX_SEC = 6 * 3600
# The timer fires every 10 min: a retry due within this margin is taken now.
RETRY_SLACK_SEC = 60


def retry_path(cfg):
    return f"{cfg.state_file}.retry" if cfg.state_file else ""


def read_retry(cfg):
    """{"urls": [...], "secrets": digest, "streak": n, "next": epoch} or None."""
    try:
        data = json.loads(Path(retry_path(cfg)).read_text()) if cfg.state_file else None
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def record_retry(cfg, urls, secrets, now, previous=None):
    """Schedule the next retry of `urls`, doubling the delay of a repeat."""
    if not cfg.state_file:
        return
    streak = (previous or {}).get("streak", 0) + 1
    delay = min(RETRY_BASE_SEC * 2 ** (streak - 1), RETRY_MAX_SEC)
    data = {
        "urls": sorted(urls),
        "secrets": secrets,
        "streak": streak,
        "next": now + delay - RETRY_SLACK_SEC,
    }
    tmp = Path(f"{retry_path(cfg)}.tmp")
    tmp.write_text(json.dumps(data) + "\n")
    os.replace(tmp, retry_path(cfg))


def clear_retry(cfg):
    if cfg.state_file:
        Path(retry_path(cfg)).unlink(missing_ok=True)


def mark_pending(config, urls):
    """A copy of config with each connector in urls described as pending."""
    out = json.loads(json.dumps(config))
    for server in out.get("connectors", {}).get("servers", {}).values():
        if server.get("url") in urls:
            server["description"] = f"{server.get('description', '')} pending".strip()
    return out


def current(cfg, opener=None):
    """(config dict or None, hash). None when Aperture's text isn't plain JSON."""
    body = get_json(f"{cfg.aperture_url}/api/config", timeout=15, opener=opener)
    try:
        parsed = json.loads(body.get("config") or "null")
    except ValueError:
        parsed = None
    return parsed, body.get("hash", "")


def put(cfg, config, digest, opener=None):
    payload = json.dumps({"config": json.dumps(config), "hash": digest}).encode()
    req = urllib.request.Request(
        f"{cfg.aperture_url}/api/config",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="PUT",
    )
    return http_json(req, timeout=30, opener=opener)


INITIALIZE = json.dumps(
    {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": {"name": "aperture-config-sync", "version": "1"},
        },
    }
).encode()


def auth_headers(server):
    """The headers Aperture itself sends this connector."""
    auth = server.get("auth") or {}
    if auth.get("type") == "bearer_token":
        return {"Authorization": f"Bearer {auth['secret']}"}
    if auth.get("type") == "api_key" and auth.get("in") == "header":
        return {auth["name"]: auth["secret"]}
    return {}


def sse_events(text):
    """The data of each complete SSE event (ended by a blank line), its `data:`
    lines joined. A trailing event without its blank line is not complete."""
    events, data = [], []
    # The last piece is an unterminated line (or "" after a final newline).
    for line in text.split("\n")[:-1]:
        line = line.removesuffix("\r")
        if line.startswith("data:"):
            data.append(line[5:].removeprefix(" "))
        elif not line and data:
            events.append("\n".join(data))
            data = []
    return events


def is_init_response(chunk):
    """The JSON-RPC response to INITIALIZE: id 1 (an integer, not `true`), and an
    InitializeResult with a string protocolVersion and object capabilities and
    serverInfo (MCP schema 2025-03-26)."""
    try:
        msg = json.loads(chunk)
    except ValueError:
        return False
    if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
        return False
    rid, result = msg.get("id"), msg.get("result")
    return (
        type(rid) is int
        and rid == 1
        and isinstance(result, dict)
        and isinstance(result.get("protocolVersion"), str)
        and isinstance(result.get("capabilities"), dict)
        and isinstance(info := result.get("serverInfo"), dict)
        and isinstance(info.get("name"), str)
        and isinstance(info.get("version"), str)
    )


def initialized(body, sse=False):
    """`body` (a whole JSON answer, or an SSE stream so far) answers INITIALIZE."""
    text = body.decode(errors="replace")
    chunks = sse_events(text) if sse else [text]
    return any(is_init_response(c) for c in chunks)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # urllib then raises the 3xx as an HTTPError


# Socket of each probe thread's open connection, from connect() on, so the wake
# can cut it at the deadline whatever phase (headers, body) it is stuck in.
_PROBE_SOCKETS = {}


class _TrackedHTTP(http.client.HTTPConnection):
    def connect(self):
        super().connect()
        _PROBE_SOCKETS[threading.get_ident()] = self.sock


class _TrackedHTTPS(http.client.HTTPSConnection):
    def connect(self):
        super().connect()
        _PROBE_SOCKETS[threading.get_ident()] = self.sock


class _TrackedHTTPHandler(urllib.request.HTTPHandler):
    def http_open(self, req):
        return self.do_open(_TrackedHTTP, req)


class _TrackedHTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(_TrackedHTTPS, req, context=self._context)


# The wake carries each connector's credential: never to another URL.
_open_no_redirect = urllib.request.build_opener(
    _NoRedirect, _TrackedHTTPHandler, _TrackedHTTPSHandler
).open


def wake(config, opener=None, sleep=time.sleep, deadline=90, clock=time.monotonic):
    """MCP-initialize each sleepy connector until it answers: its socket proxy
    wakes the backend, and the backend has started its MCP server (a stdio
    bridge spawns its child on initialize). Returns the URLs not ready within
    `deadline` seconds. Each connector is probed in a daemon thread that is not
    waited for past the deadline, whatever its socket does."""
    opener = opener or _open_no_redirect
    servers = config.get("connectors", {}).get("servers", {})
    sleepy = [s for s in servers.values() if s.get("send_caller_identity")]
    end = clock() + deadline

    def answered(r):
        if "text/event-stream" in (r.headers.get("Content-Type") or ""):
            body = b""
            # read1: one socket read at most, so a complete event returns at once.
            while chunk := r.read1(65536):
                body += chunk
                if initialized(body, sse=True):
                    return True
            return False
        # Plain JSON: whole, so a body short of its Content-Length raises
        # IncompleteRead instead of passing as a complete-looking prefix.
        return initialized(r.read())

    def ready(server):
        req = urllib.request.Request(
            server["url"],
            data=INITIALIZE,
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
                **auth_headers(server),
            },
            method="POST",
        )
        slept = 0
        while True:
            left = min(end - clock(), deadline - slept)
            if left <= 0:
                return False
            try:
                with opener(req, timeout=max(1, left)) as r:
                    if answered(r) and end - clock() > 0:
                        return True
            except (OSError, http.client.HTTPException):  # IncompleteRead included
                pass
            finally:
                _PROBE_SOCKETS.pop(threading.get_ident(), None)
            pause = min(10, end - clock(), deadline - slept)
            if pause <= 0:
                return False
            sleep(pause)
            slept += pause

    results = {}

    def probe(i, server):
        try:
            results[i] = ready(server)
        except Exception:  # noqa: BLE001 - a read cut at the deadline fails oddly; not ready
            results[i] = False

    threads = [
        threading.Thread(target=probe, args=(i, s), daemon=True)
        for i, s in enumerate(sleepy)
    ]
    for t in threads:
        t.start()
    stop = time.monotonic() + deadline
    for t in threads:
        t.join(max(0, stop - time.monotonic()))
    # A probe still on the wire: shut its socket (close alone does not wake a
    # blocked recv), so the read fails and the thread ends.
    for t in threads:
        if t.is_alive() and (sock := _PROBE_SOCKETS.get(t.ident)) is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            t.join(5)
    return [s["url"] for i, s in enumerate(sleepy) if not results.get(i)]


def run(cfg, opener=None, sleep=time.sleep, attempts=5, clock=time.time):
    base = json.loads(Path(cfg.base_config).read_text())
    try:
        ids = gate_ids(get_json(cfg.gate_models_url, timeout=15, opener=opener))
        claude = claude_ids(cfg, opener=opener)
    except (OSError, ValueError) as e:
        log(f"model list unreadable ({e}); Aperture left as is")
        return 0
    want = desired(base, ids, cfg, claude)
    for cid in missing_secrets(base, cfg):
        log(f"connector {cid}: secret unset, left out")
    count = len(want["providers"][cfg.provider]["models"])
    secrets = secrets_digest(want)
    # A new secret, or a connector left unready by the last push (no digest).
    stale = bool(cfg.state_file) and pushed_digest(cfg) != secrets
    retry = read_retry(cfg) if stale else None

    woken = False
    for attempt in range(1, attempts + 1):
        try:
            have, digest = current(cfg, opener=opener)
            if comparable(have) == comparable(want) and not stale:
                log(f"unchanged ({count} gate models)")
                return 0
            if not stale and only_shrunk(
                have, want, (cfg.provider, cfg.anthropic_provider)
            ):
                log(f"model list shrank to {count}; Aperture left as is")
                return 0
            if (
                retry
                and clock() < retry.get("next", 0)
                and retry.get("secrets") == secrets
                and comparable(have)
                == comparable(mark_pending(want, set(retry.get("urls", []))))
            ):
                log(
                    f"{len(retry.get('urls', []))} connector(s) still pending; retry "
                    f"{retry.get('streak', 0) + 1} at "
                    f"{time.strftime('%H:%M', time.localtime(retry.get('next', 0)))}"
                )
                return 0
            if not cfg.apply:
                log(f"would push {count} gate models (dry run)")
                return 0
            if not woken:
                unready = wake(want, opener=opener, sleep=sleep)
                for url in unready:
                    log(f"{url} not ready; pushing again next run")
                # An identical PUT keeps a connector's old (possibly empty) tool
                # list, so an unready one is pushed marked "pending": the next
                # push, once it answers, differs and makes Aperture re-list it.
                want = mark_pending(want, set(unready))
                woken = True
                if unready and cfg.state_file:
                    # Before the PUT: a lost answer or a later write error must
                    # still leave the next run pushing again.
                    try:
                        record_digest(cfg, "")
                        record_retry(cfg, unready, secrets, clock(), retry)
                    except OSError as e:
                        log(f"{cfg.state_file} unwritable ({e}); not pushing")
                        return 1
            result = put(cfg, want, digest, opener=opener)
            if result.get("success"):
                why = " (secrets changed or a connector was unready)" if stale else ""
                log(
                    f"pushed {count} gate models{why} (hash {digest} -> {result.get('hash')})"
                )
                if not unready:
                    try:
                        clear_retry(cfg)
                        record_digest(cfg, secrets)
                    except OSError as e:
                        log(
                            f"pushed, but {cfg.state_file} unwritable ({e}): next run pushes again"
                        )
                return 0
            err = (result.get("error") or {}).get("message") or result.get("message")
        except (OSError, ValueError) as e:
            err = str(e)
        log(f"attempt {attempt}/{attempts} failed: {err}")
        if attempt < attempts:
            sleep(5)
    return 1


def main(argv=None, env=None):
    del argv
    cfg = Config.from_env(env)
    if not cfg.aperture_url or not cfg.base_config:
        log("APERTURE_URL and APERTURE_BASE_CONFIG are required")
        return 1
    return run(cfg)


if __name__ == "__main__":
    sys.exit(main())
