"""Deterministic half of the review gate (.github/workflows/review-gate.yml).

The `review-gate` status is the only merge requirement of ruleset `main` besides
the CI checks. It is green on the PR head when Nico approved that commit, whoever
wrote the PR, and absent otherwise: GitHub blocks a merge on a missing required
status too. A pending one would hide green CI from whoever waits for the required
checks: Renovate's automerge, and T3 Code's PR watch, which never woke its agent.
Run from main, never from the PR head.
Prints a JSON decision: head, description and state (success, or null: not approved;
the workflow posts nothing, or takes an earlier green back).

Usage: review_gate.py PR_JSON REVIEWS_JSON
  PR_JSON       `gh api repos/{repo}/pulls/{n}`
  REVIEWS_JSON  `gh api --paginate --slurp repos/{repo}/pulls/{n}/reviews`
"""

import json
import sys

HUMAN = "nSimonFR"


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
        state, description = None, ""
    return {"head": head, "state": state, "description": description}


def main(argv):
    pr = json.load(open(argv[1]))
    reviews = [r for page in json.load(open(argv[2])) for r in page]
    print(json.dumps(decide(pr, reviews)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
