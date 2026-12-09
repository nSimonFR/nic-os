# shellcheck shell=bash
# Fetch mail, then keep the socket-activated Paperless stack awake until its work
# is done. Asleep, nothing runs: the consumer, Celery and beat sleep with the web
# tier, and a worker stopped by the idle timer loses the task it was running.
#
# 1. `paperless-manage mail_fetcher` queues one consume task per new attachment
#    (no web tier needed; tasks wait in Redis).
# 2. While a task is pending or running, or the consume folder holds a file,
#    hit the proxy once a minute: the first request wakes the stack, each one
#    resets its idle timer.
#
# Env: PROXY_URL, CONSUME_DIR, MAX_SECONDS.

pending() {
  # A queued task waits as long as the backlog (the Papra import queues ~400
  # OCR jobs). A "started" row older than MAX_SECONDS is a worker stopped
  # mid-task: it never finishes.
  runuser -u postgres -- psql -d paperless -tAc \
    "SELECT count(*) FROM documents_paperlesstask
       WHERE (status = 'pending' AND date_created > now() - interval '3 days')
          OR (status = 'started' AND date_started > now() - interval '$MAX_SECONDS seconds')"
}

queued_files() {
  find "$CONSUME_DIR" -type f ! -name '.*' -mmin "-$((MAX_SECONDS / 60))" -print -quit
}

busy() {
  [ "$(pending)" != 0 ] || [ -n "$(queued_files)" ]
}

paperless-manage mail_fetcher || echo "mail fetch failed, draining anyway" >&2

busy || exit 0
deadline=$(($(date +%s) + MAX_SECONDS))
echo "work queued, keeping Paperless awake"
while [ "$(date +%s)" -lt "$deadline" ]; do
  curl -s -o /dev/null --max-time 120 "$PROXY_URL" || true
  sleep 60
  busy || {
    echo "drained"
    exit 0
  }
done
echo "still busy after ${MAX_SECONDS}s, giving up until the next run" >&2
