---
name: catch-up
description: Get the user back into an old thread — check whether its work is still needed, then either close it out and settle it, or bring the branch up to date and explain in 15 seconds where it stands. Use when the user says "catch up", "catch me up", "rattrape-moi" or "remets-moi dedans" in a thread. Not for a digest of Slack, mail or meetings.
---
<!-- vendored via npx skills add t3dotgg/tstack@catch-up (commit b4260d8), then adapted -->

# /catch-up

The request authorizes, for this thread's own work only: closing its PRs and issues, updating
its branch, stopping what it started, settling it. Never merge, never touch someone else's PR
or issue, and never comment there without the user's go on the exact text. The repo's
`AGENTS.md` wins (account, worktrees, commits).

## 1. Still needed?

Trust live state, not the thread's memory: re-read the thread's goal, `git fetch`, then check
its PRs, issues and the default branch.

- Our PR already merged or closed? Merged: is it deployed, and is anything promised still open?
- Does the problem still exist on the default branch, or was it fixed, removed or obsoleted?
- Is someone else further along (merged fix, more advanced open PR)?
- Still worth the user's attention?

No code in the thread (research, purchase, admin)? Ask the same of its real subject: the
deadline, the reply awaited, the decision made since.

**DROP** only on clear evidence, finished work included. Borderline: **CONTINUE**.

## 2A. DROP

1. **Save.** Uncommitted or unpushed work that exists nowhere else: name it and ask before
   going on. Settling may auto-land commits (a `runOnSettle` action in `t3.json`): if dropped
   commits would land, don't settle; say so.
2. **Close** this thread's open PRs and the issues it opened, with a one-line reason. If a
   teammate's *open* PR takes over, leave the shared issue open for it and put a draft
   comment for their PR in the receipt (ours closed in favor of theirs, link).
3. **Clean up** the processes, scheduled tasks and temp resources this thread started, by recorded
   handle only (task id, PID after checking its command line, name), never by port or pattern.
   `unwatch_pull_request` if watching. List what you left.
4. **Settle.** All of it succeeded and nothing awaits the user: `t3_thread_organize` `settle` as
   the last tool call, then a receipt of a few lines: why, what was closed, what was left.
   Otherwise leave the thread open and name the blocker.

## 2B. CONTINUE

1. **Update the branch**, leaving uncommitted edits alone (dirty tree: use a disposable worktree).
   - Read what changed on base since the branch left it: moved paths, changed APIs or
     invariants. A clean merge does not prove the change still fits. If it no longer fits,
     push nothing and give the smallest credible rewrite as the next step.
   - Pushed branch: merge base into it only if it conflicts or the repo requires it current,
     never force-push. Never-pushed branch: rebase.
   - Run the checks for the touched area, then push if a PR exists.
2. **Explain**, thread left unsettled, in the user's language, readable in 15 seconds, no commit log:
   - **What this is:** the problem and why it still matters, one sentence.
   - **Where it's at:** PR link, what works, live CI and review state.
   - **What's left:** 1–3 bullets, real blockers only.
   - **Next step:** one action or one decision, recommendation first.
