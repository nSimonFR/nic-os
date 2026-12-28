"""Secrets are generated at run time: literal ones would trip the repo's gitleaks scan."""

import json
import os
import random
import string
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parent.parent / "claude-mask-secrets.py"
RNG = random.Random(7)


def rand(n, alphabet=string.ascii_letters + string.digits):
    return "".join(RNG.choice(alphabet) for _ in range(n))


def bash(stdout):
    return {"stdout": stdout, "stderr": "", "interrupted": False, "isImage": False}


def run(response, dirs="/nonexistent", **env):
    event = json.dumps({"tool_name": "Bash", "tool_response": response})
    result = subprocess.run(
        [sys.executable, SCRIPT],
        input=event,
        capture_output=True,
        text=True,
        check=True,
        env={**os.environ, "MASK_SECRET_DIRS": str(dirs), **env},
    )
    return json.loads(result.stdout)["hookSpecificOutput"] if result.stdout else None


@pytest.mark.parametrize(
    ("template", "secret"),
    [
        ("api key: {}", rand(43)),
        ("> x-api-key: {}", rand(43)),
        ("**New password:** `{}`", rand(19) + "7!"),
        ("password={}", rand(19) + "7"),
        ("postgresql://bob:{}@db.host:5432/app", rand(24)),
        ("ghp_{}", rand(36)),
        ("https://api.telegram.org/bot{}/sendMessage", "8123456789:AA" + rand(33)),
        ("CLOUDFLARE_API_TOKEN={}", rand(40)),
        ("Authorization: Bearer {}", rand(47) + "4"),
        ('{{"access_token":"{}"}}', rand(40)),
        ("fc-{}", rand(32, "0123456789abcdef")),
        ("sk-ant-oat01-{}", rand(95)),
        ("Cookie: session={}", rand(60)),
    ],
)
def test_masks(template, secret):
    out = run(bash("before\n" + template.format(secret) + "\nafter\n"))
    text = out["updatedToolOutput"]["stdout"]
    assert secret not in json.dumps(out)
    assert text.startswith("before\n") and text.endswith("\nafter\n")


@pytest.mark.parametrize(
    "text",
    [
        "commit " + rand(40, "0123456789abcdef"),
        "got: sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
        "password: process.env.POSTGRES_PASSWORD, port: 5432",
        "Authorization: Bearer KeeperHash.placeholderText",
        "https://github.com/nSimonFR/nic-os/pull/1",
    ],
)
def test_leaves_ordinary_output_alone(text):
    assert run(bash(text)) is None


def test_masks_agenix_values_whatever_their_shape(tmp_path):
    (tmp_path / "odd").write_text("plain.value-with/odd=shape\n")
    (tmp_path / "env").write_text(
        "BASE_URL=https://example.org\nAPI_KEY=correcthorsebattery\n"
    )
    out = run(
        bash("plain.value-with/odd=shape https://example.org correcthorsebattery"),
        tmp_path,
    )
    expected = "[masked secret: odd] https://example.org [masked secret: env/API_KEY]"
    assert out["updatedToolOutput"] == bash(expected)


def test_keeps_the_shape_of_any_tool(tmp_path):
    (tmp_path / "t").write_text("plain.value-with/odd=shape")
    read = {
        "type": "text",
        "file": {"content": "a plain.value-with/odd=shape", "numLines": 1},
    }
    masked = run(read, tmp_path)["updatedToolOutput"]
    assert masked == {
        "type": "text",
        "file": {"content": "a [masked secret: t]", "numLines": 1},
    }


def test_agenix_values_are_masked_without_gitleaks(tmp_path):
    (tmp_path / "t").write_text("plain.value-with/odd=shape")
    out = run(bash("plain.value-with/odd=shape"), tmp_path, GITLEAKS="/nonexistent")
    assert out["updatedToolOutput"]["stdout"] == "[masked secret: t]"
