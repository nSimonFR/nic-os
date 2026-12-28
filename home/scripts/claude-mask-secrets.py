"""PostToolUse hook: replace secrets in a tool's output before Claude reads it.

Two detectors: the exact values of the agenix secrets this user can read, and gitleaks
for everything else. Any failure leaves the output as it is: a broken hook must not
stop the work.
"""

import glob
import json
import os
import re
import subprocess
import sys

MASK = "[masked secret: {}]"
# In an env-style file only these names hold secrets; the rest is URLs, users, ports.
SECRET_NAME = re.compile(r"key|token|secret|passw|pwd|_pw$|credential|salt", re.I)
MIN_LENGTH = 12


def strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for value in node.values():
            yield from strings(value)
    elif isinstance(node, list):
        for value in node:
            yield from strings(value)


def replace(node, table):
    if isinstance(node, str):
        for secret, label in table:
            node = node.replace(secret, MASK.format(label))
        return node
    if isinstance(node, dict):
        return {key: replace(value, table) for key, value in node.items()}
    if isinstance(node, list):
        return [replace(value, table) for value in node]
    return node


def known_secrets(dirs):
    """{value: label} of the decrypted agenix files this user can read."""
    found = {}
    for path in (p for d in dirs for p in glob.glob(os.path.join(d, "*"))):
        name = os.path.basename(path)
        try:
            with open(path, encoding="utf-8") as file:
                text = file.read(65536).strip()
        except (OSError, UnicodeDecodeError):
            continue
        if "\n" not in text and not re.match(r"(export )?\w+=", text):
            if len(text) >= MIN_LENGTH and " " not in text:
                found[text] = name
            continue
        for key, value in re.findall(
            r"^\s*(?:export )?([\w.-]+)\s*[=:]\s*(\S+)\s*$", text, re.M
        ):
            value = value.strip("\"'")
            if SECRET_NAME.search(key) and len(value) >= MIN_LENGTH:
                found[value] = f"{name}/{key}"
    return found


def gitleaks(text):
    command = [
        os.environ.get("GITLEAKS", "gitleaks"),
        "stdin",
        "--no-banner",
        "--exit-code=0",
    ]
    command += ["--log-level=error", "--report-format=json", "--report-path=-"]
    # A decoded value is not in the text, so it could not be replaced.
    command += ["--max-decode-depth=0"]
    if config := os.environ.get("GITLEAKS_MASK_CONFIG"):
        command.append(f"--config={config}")
    run = subprocess.run(
        command, input=text, capture_output=True, text=True, timeout=8, check=True
    )
    return {
        f["Secret"]: f["RuleID"] for f in json.loads(run.stdout or "[]") if f["Secret"]
    }


def mask(output, dirs):
    text = "\n".join(strings(output))
    found = {}
    try:
        found = gitleaks(text)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        print(f"mask-secrets: gitleaks: {type(error).__name__}", file=sys.stderr)
    found.update({v: label for v, label in known_secrets(dirs).items() if v in text})
    # Longest first: one secret can contain another.
    table = sorted(found.items(), key=lambda item: -len(item[0]))
    return replace(output, table), sorted(set(found.values()))


def main():
    event = json.load(sys.stdin)
    output = event.get("tool_response")
    dirs = os.environ.get("MASK_SECRET_DIRS", "/run/agenix").split(":")
    masked, labels = mask(output, dirs)
    if masked == output:
        return
    note = (
        f"Secrets were masked in this output ({', '.join(labels)}). Do not try to print them; "
        "pass a secret from its file or variable straight to the command that needs it."
    )
    result = {
        "hookEventName": "PostToolUse",
        "updatedToolOutput": masked,
        "additionalContext": note,
    }
    json.dump({"hookSpecificOutput": result}, sys.stdout)


if __name__ == "__main__":
    main()
