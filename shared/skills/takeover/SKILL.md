---
name: takeover
description: Finish work someone else started — a teammate's PR, a branch, or another agent's thread — while keeping their credit. Use when the user says "take over", "takeover", "reprends la PR / la branche / le thread de …". Not for coming back to this thread's own work (use catch-up).
---
<!-- vendored via npx skills add t3dotgg/tstack@takeover (commit b4260d8), then adapted -->

# /takeover <PR, branch or thread>

You now own the original goal, not the existing implementation: don't defend it because it is
already built. Never merge. Never push to, comment on or close the original PR without the
user's go (for a comment, on the exact text).

1. **Inherit.** Read the source: goal, linked ticket, review findings, the user's later
   corrections (a T3 thread: `t3_thread_read`). Resolve it to the real code at its current head,
   uncommitted work included. The handoff is context, not proof. A T3 thread still running on it:
   say so and ask before starting, two agents must not edit the same branch.
2. **Branch.** Default: a new branch, in its own worktree, that starts from the original head, so
   their commits keep their authorship; your fixes are separate commits. Uncommitted source work does not follow: copy it over first
   (`git diff --binary HEAD` applied there, plus untracked files), leave the source untouched, and
   commit it on its own before step 3. Continue in place or
   stacked only when asked, or when the source is the user's own agent thread and is stopped.
3. **Update.** Read what changed on the intended base since they branched: solved elsewhere, APIs
   or ownership moved, code deleted? Superseded: report the evidence and stop. Otherwise merge
   base in (no rebase, it rewrites their commits), and rework what the same goal needs, nothing
   more. Simplify without dropping intended behavior.
4. **Prove.** Reproduce the original failure yourself, then the realistic workflow; green mocked
   tests are not proof. Recheck the source PR: it may have moved while you worked.
5. **Ship** with the `pr` skill if a PR is wanted. In the body, link the original PR and name its
   authors. Keep existing `Co-authored-by` trailers; where the repo squashes, the human authors
   need one in the squash message too, from their commits' identity, never a guessed email.

Report what you inherited, what you changed, how it was proven, what is unverified, and the
decision left: usually whether to close the original PR, with a draft comment for its author.
