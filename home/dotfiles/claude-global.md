@~/.claude/claude-global-prompt.md

## Root on rpi5

Try `mac-sudo <cmd>` first: it asks the user for a Bitwarden approval on their
Mac, and works over plain `ssh -o BatchMode=yes rpi5 "mac-sudo bash -c '…'"`.
Batch the work into one call, and warn the user with `send_to_user` just before
it, since the approval times out quickly.

`sudo: a terminal is required to read the password` or `a password is required`
means the approval was missed or refused, not that `mac-sudo` is broken. Say so,
and retry once after the user replies. Never retry `mac-sudo` in a loop. If it
still fails, ask for the password with `request_secret` (`delivery: "file"`) and
run `sudo -S -p '' <cmd> < "$file"`. sudo caches nothing, so use one
`sudo bash -c '…'`.


Version everything you build: commit per iteration (`git init` if outside a repo), then offer a private `nSimonFR` remote pushed as `nSimonFR-ai`.

## Job hunting

CV, job applications or my work record (incl. "help me apply to <URL>"):
work in `~/MyDocuments/PERSO/career` and read its `AGENTS.md` first.
