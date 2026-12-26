---
name: sol-loop
description: Have a model from another provider (GPT Sol) review the current change in a loop, fixing or disputing each finding until it approves. Use only when the user says "sol loop" or "/sol-loop"; never start it on your own, it spends a small shared quota.
---
<!-- vendored via npx skills add t3dotgg/tstack@sol-loop (commit b4260d8), then adapted -->

# /sol-loop

Make the smallest changes that satisfy the reviewer, and push back on scope creep.

**Private employer code** (Trusk included) goes to the user's personal ChatGPT account: name the
repo and get a yes before the first round, unless they already gave it in this thread.

## Reviewer

GPT Sol, newest version, unless the user names a model. If you are a GPT model yourself, use
Claude Opus instead: the point is another provider. In T3: `delegate_task` with
`role: "review"`, `target: {"providerInstanceId": "codex", "model": "gpt-6.1-sol", "options":
{"reasoningEffort": "high"}}` (`orchestrator_capabilities` with `search` lists newer ones).
Outside T3: `codex exec -s read-only -m <model> -` with the brief on stdin. Quota or provider
error (429 `usage_limit_reached`): report it with the reset time, never switch models silently.

Up to 3 rounds; 5 for security, auth, data loss or concurrency. Stop early when a round has only
nits, or when your fixes touched only docs, comments, formatting or redundant tests.

## Loop

1. **Scope.** `git status --short`: unrelated changes stay out (ask if they overlap). Base is
   `git merge-base HEAD origin/<base>` after a fetch. Run the relevant checks first.
2. **Brief** the reviewer:
   ```
   Review only. Do not edit, commit, push, comment on PRs, or start subagents.
   Repo: <abs path>
   Base: <sha> (`git diff <base> [-- <paths>]`, plus untracked files in `git status --short`)
   Intent: <1-2 sentences>
   Out of scope: <scope>
   Checks: <results; note missing or already failing>

   Read the surrounding code. Find real bugs, broken callers, mismatches with the intent.
   Skip style unless it hides a bug. Favor the smallest change. Flag unneeded code and
   low-value tests. Ask for a test only if you name the realistic regression it catches.

   Severity: blocker (intent is broken), should (real bug callers will hit), nit (the rest).
   Reply format:
   VERDICT: APPROVE or CHANGES
   S1 [blocker|should|nit] <file>:<line> <issue>. Fix: <suggestion>
   ```
3. **Judge** each finding against the code yourself; rare edge cases and bare "add a test" are
   nits whatever their label. Agree: smallest fix, proven. Disagree: answer with evidence
   (`file:line`, output). Nit: decline in one line.
   If review fixes grow the diff meaningfully (`git diff --shortstat <base>`), stop and ask.
4. **Again** only if a blocker or `should` is open, or behavior changed since the last review: a
   fresh delegate with the original brief, what you fixed or disputed and why, and the diff since
   the last round. It checks only open findings and changed code, marking each old ID
   `resolved` or `still open: <reason>`.

## Finish

Approved means no open blocker or `should` on the current diff; running out of rounds is not
approval: give both sides in 2-3 lines and let the user decide. Don't push during the loop, nor
after it unless asked (from `/pr`, that is asked). With a PR, add to its body:
`Reviewed with sol-loop: <N> rounds with <model>. Verdict: <approved | not approved>.`

Report rounds, model, diff size before and after, what changed, findings declined.
