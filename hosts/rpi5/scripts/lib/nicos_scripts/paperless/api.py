"""A small Paperless-ngx REST client: basic auth, paging, multipart upload.

Talks to the socket-activate proxy, so the first call wakes the stack and every
call keeps it awake for another idle period.
"""

import base64
import http.client
import json
import mimetypes
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

from ..httpjson import http_json

# Paperless' MATCH_AUTO: the classifier learns the object from the documents
# that carry it, so imported tags keep tagging new documents with no LLM.
MATCH_AUTO = 6
MATCH_NONE = 0

# Tag on documents that arrive with their metadata already right (Papra import,
# woob bills): the AI-suggestions workflow skips them instead of overwriting it.
NO_AI_TAG = "no-ai"

# The proxy drops a connection now and then while the stack restarts or is
# busy; GET and PATCH are idempotent, so they are sent again.
RETRIES = 5
RETRY_METHODS = {"GET", "PATCH"}


class Paperless:
    def __init__(self, url, user, password, opener=None, timeout=120, sleep=time.sleep):
        self.url = url.rstrip("/")
        token = base64.b64encode(f"{user}:{password}".encode()).decode()
        self.headers = {
            "Authorization": f"Basic {token}",
            "Accept": "application/json; version=10",
        }
        self.opener = opener
        self.timeout = timeout
        self.sleep = sleep

    @classmethod
    def from_env(cls, env):
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            return cls(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )

    def _req(self, method, path, payload=None):
        data, headers = None, dict(self.headers)
        if payload is not None:
            data = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(
            self._abs(path), data=data, headers=headers, method=method
        )
        tries = RETRIES if method in RETRY_METHODS else 1
        for attempt in range(1, tries + 1):
            try:
                return http_json(req, timeout=self.timeout, opener=self.opener)
            except urllib.error.HTTPError as e:
                if e.code < 500 or attempt == tries:
                    raise
            except (urllib.error.URLError, http.client.HTTPException, OSError):
                if attempt == tries:
                    raise
            self.sleep(5 * attempt)

    def _abs(self, path):
        return path if path.startswith("http") else f"{self.url}{path}"

    def get(self, path):
        return self._req("GET", path)

    def post(self, path, payload):
        return self._req("POST", path, payload)

    def patch(self, path, payload):
        return self._req("PATCH", path, payload)

    def all(self, path):
        """Every result of a paged list endpoint."""
        sep = "&" if "?" in path else "?"
        nxt, out = f"{path}{sep}page_size=100", []
        while nxt:
            page = self.get(nxt)
            out += page.get("results", [])
            nxt = page.get("next")
        return out

    def by_name(self, path):
        return {o["name"]: o for o in self.all(path)}

    def ensure(self, endpoint, name, **extra):
        """Id of the object called `name`, creating it when missing."""
        found = self.by_name(endpoint).get(name)
        if found:
            return found["id"]
        return self.post(endpoint, {"name": name, **extra})["id"]

    def upload(self, filename, data, fields):
        """POST /api/documents/post_document/ -> the consume task's id.

        `fields` is a list of (name, value) pairs: `tags` repeats.
        """
        body, ctype = multipart(fields, filename, data)
        headers = dict(self.headers, **{"Content-Type": ctype})
        req = urllib.request.Request(
            self._abs("/api/documents/post_document/"),
            data=body,
            headers=headers,
            method="POST",
        )
        with (self.opener or urllib.request.urlopen)(req, timeout=self.timeout) as resp:
            return json.loads(resp.read().decode() or "null")


def no_ai_tag(client):
    """Id of NO_AI_TAG; never auto-matched, or the classifier would spread it."""
    return client.ensure("/api/tags/", NO_AI_TAG, matching_algorithm=MATCH_NONE)


def multipart(fields, filename, data):
    boundary = f"----nicos{uuid.uuid4().hex}"
    sep = f"--{boundary}".encode()
    body = bytearray()
    for key, value in fields:
        if value is None:
            continue
        body += sep + b"\r\n"
        body += f'Content-Disposition: form-data; name="{key}"\r\n\r\n'.encode()
        body += f"{value}\r\n".encode()
    ctype = mimetypes.guess_type(filename)[0] or "application/octet-stream"
    quoted = urllib.parse.quote(filename)
    body += sep + b"\r\n"
    body += (
        f'Content-Disposition: form-data; name="document"; '
        f"filename*=UTF-8''{quoted}\r\n"
        f"Content-Type: {ctype}\r\n\r\n"
    ).encode()
    body += data + b"\r\n"
    body += f"--{boundary}--\r\n".encode()
    return bytes(body), f"multipart/form-data; boundary={boundary}"
