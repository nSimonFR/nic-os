"""Deterministic half of the review gate (.github/workflows/review-gate.yml).

The `review-gate` status is the only merge requirement of ruleset `main` besides
the CI checks. It is green on the PR head when Nico approved that commit, whoever
wrote the PR, and pending otherwise. Run from main, never from the PR head.
Prints a JSON decision: head, state (success, pending, or null: post nothing)
and description.

Usage: review_gate.py PR_JSON REVIEWS_JSON
  PR_JSON       `gh api repos/{repo}/pulls/{n}`
  REVIEWS_JSON  `gh api --paginate --slurp repos/{repo}/pulls/{n}/reviews`
"""

import json
import sys

HUMAN = "nSimonFR"
# Renovate merges through its ruleset bypass and waits on every status it
# sees: a pending one would stop its automerge.
RENOVATE = "nic-os-renovate[bot]"


def approved(reviews, login, head):
    """`login`'s latest verdict (not a plain comment) approves `head`."""
    verdicts = [
        r
        for r in reviews
        if (r.get("user") or {}).get("login") == login and r.get("state") != "COMMENTED"
    ]
    if not verdicts:
        return False
    last = max(verdicts, key=lambda r: r.get("submitted_at") or "")
    return last.get("state") == "APPROVED" and last.get("commit_id") == head


def decide(pr, reviews):
    head = (pr.get("head") or {}).get("sha", "")
    if approved(reviews, HUMAN, head):
        state, description = "success", "Nico approved this commit"
    else:
        state, description = "pending", "Waiting for Nico's approval"
    if (pr.get("user") or {}).get("login") == RENOVATE and state != "success":
        state = None
    return {"head": head, "state": state, "description": description if state else ""}


def main(argv):
    pr = json.load(open(argv[1]))
    reviews = [r for page in json.load(open(argv[2])) for r in page]
    print(json.dumps(decide(pr, reviews)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
