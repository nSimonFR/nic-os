@~/.claude/claude-global-prompt.md

## Root on rpi5

`mac-sudo bash -c '…'` (one batched call), after warning the user with
`send_to_user`: it needs a quick Bitwarden approval on their Mac. `a terminal is
required` = approval missed, not broken: retry once, never loop. Then
`request_secret` (`delivery: "file"`) and `sudo -S -p '' bash -c '…' < "$file"`.

## Waiting on rpi5

T3 there runs Ferrum: `t3_background_wait` always fails, and a T3 restart kills
background jobs without waking the thread. Before ending a turn on one, also
`schedule_task` a one-off wake-up in this thread for when it should be done ("check
<job>: finished, or restart it"). Delete it once the job has reported.

## Git config

Never write a scratchpad or `/tmp` path into a git config (`credential.helper`,
hooks, `core.*`): the file outlives the session and breaks every later `git pull`.
To try a helper, pass it per command (`git -c credential.helper=… pull`). Restore any
config you changed before the turn ends.

Version everything you build: commit per iteration (`git init` if outside a repo), then offer a private `nSimonFR` remote pushed as `nSimonFR-ai`.

## Job hunting

CV, job applications or my work record (incl. "help me apply to <URL>"):
work in `~/MyDocuments/PERSO/career` and read its `AGENTS.md` first.
