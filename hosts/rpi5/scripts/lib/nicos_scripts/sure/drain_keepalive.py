"""Hold Sure awake while Sidekiq still has queued work.

Sidekiq runs inside `sure-web`, which stops 10 minutes after the last HTTP connection
(`systemd-socket-proxyd --exit-idle-time=600s`, `StopWhenUnneeded`), whatever its queue
depth. Measured 2026-09-04..09-08: ~7 minutes awake a day against ~7.6 hours of queued
LLM work.

The proxy's idle timer restarts on every connection, so this timer makes one HTTP
request to the wake URL inside each idle window, ONLY while queues are non-empty.

Counts Sidekiq's *queues* (Redis lists) only. `retry`, `schedule` and `dead` hold
future-dated or abandoned jobs, and `dead` is never empty here: counting it would keep
Sure awake forever.
"""

from ..logs import logger
from ..secrets import env_int, env_str

TAG = "sure-drain-keepalive"

DEFAULT_REDIS_CLI = "redis-cli"
DEFAULT_REDIS_DB = 2
DEFAULT_CURL = "curl"
# The socket-activation proxy's listen address (hosts/rpi5/finance/sure.nix externalPort).
# Must be the PROXY, not the backend: connecting straight to sure-web bypasses
# the proxy and so does not reset --exit-idle-time.
DEFAULT_WAKE_URL = "http://127.0.0.1:13334/sure/up"
# Rails cold start is ~30s and the readyProbe allows 60s, so a wake that has to
# boot Puma needs headroom or every first poke reports failure.
DEFAULT_TIMEOUT = 90
# Sure's config/sidekiq.yml. `scheduled` is a real queue here (sidekiq-cron
# pushes SyncHourlyJob etc. into it), so a backlog there deserves a wake too.
# The ai_* queues belong to the `ai` capsules: high/low up to v2026.12.9, then
# interactive/prompt/background. An unused queue has length 0, so listing both is safe.
DEFAULT_QUEUES = (
    "scheduled,high_priority,medium_priority,low_priority,default,"
    "ai_high_priority,ai_low_priority,ai_interactive,ai_prompt,ai_background"
)


class Config:
    redis_cli: str = DEFAULT_REDIS_CLI
    redis_db: int = DEFAULT_REDIS_DB
    curl: str = DEFAULT_CURL
    wake_url: str = DEFAULT_WAKE_URL
    timeout: int = DEFAULT_TIMEOUT
    queues: tuple = ()

    def __init__(self, **kw):
        for k, v in kw.items():
            setattr(self, k, v)

    @classmethod
    def from_env(cls, env=None):
        raw = env_str("SIDEKIQ_QUEUES", DEFAULT_QUEUES, env)
        return cls(
            redis_cli=env_str("REDIS_CLI_BIN", DEFAULT_REDIS_CLI, env),
            redis_db=env_int("REDIS_DB", DEFAULT_REDIS_DB, env),
            curl=env_str("CURL_BIN", DEFAULT_CURL, env),
            wake_url=env_str("WAKE_URL", DEFAULT_WAKE_URL, env),
            timeout=env_int("WAKE_TIMEOUT", DEFAULT_TIMEOUT, env),
            queues=tuple(q.strip() for q in raw.split(",") if q.strip()),
        )


def queue_depths(cfg, run):
    """{queue: pending} for each of `cfg.queues`, via LLEN.

    A queue whose LLEN does not parse maps to None rather than 0: an
    unreachable or restarting Redis reads exactly like an empty queue, and
    treating it as empty would let the worker sleep through a real backlog —
    the silent failure this whole unit exists to prevent.
    """
    depths = {}
    for q in cfg.queues:
        out = run([cfg.redis_cli, "-n", str(cfg.redis_db), "llen", f"queue:{q}"])
        try:
            depths[q] = int((out or "").strip())
        except ValueError:
            depths[q] = None
    return depths


def summarize(depths):
    """Only the non-empty queues, biggest first — the journal line's payload."""
    busy = sorted(((q, n) for q, n in depths.items() if n), key=lambda kv: -kv[1])
    return ", ".join(f"{q}={n}" for q, n in busy)


def wake(cfg, run):
    run(
        [
            cfg.curl,
            "-s",
            "-o",
            "/dev/null",
            "--max-time",
            str(cfg.timeout),
            cfg.wake_url,
        ]
    )


def main(argv=None, env=None, run=None, log=None):
    import subprocess

    cfg = Config.from_env(env)
    log = log or logger(TAG)
    if run is None:

        def run(cmd):
            return subprocess.run(
                cmd, capture_output=True, text=True, check=False
            ).stdout

    depths = queue_depths(cfg, run)

    unreadable = [q for q, n in depths.items() if n is None]
    if unreadable:
        # Fail loudly instead of guessing. systemd records it and the
        # systemd-failed alert picks it up; guessing "empty" here is what a
        # silent multi-day stall looks like.
        log(f"FATAL cannot read queue depth for: {', '.join(unreadable)}")
        return 1

    total = sum(depths.values())
    if total == 0:
        log("nothing queued — letting Sure sleep")
        return 0

    wake(cfg, run)
    log(f"{total} jobs pending ({summarize(depths)}) — held awake")
    return 0
