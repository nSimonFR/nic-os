# 0012 — BeAsT is back, as an on-demand T3 Code host

**Date:** 2026-11-30 · **Status:** Accepted · **Supersedes:** 0010

## Context

ADR 0010 froze BeAsT until 2027-01. It was rebuilt on 2026-11-29 and now runs a
T3 Code server (`hosts/beast/t3code.nix`), linked from the Mac and the rpi5, so
agents can run threads on its 16 cores and 30 GB instead of the rpi5's 4 GB.
It had been left on around the clock to keep that server reachable.

## Decision

- The freeze is lifted: BeAsT takes feature work again.
- It stays off unless woken, like before the freeze: `beast-wake` from the
  rpi5 arms the 1 h auto-poweroff. T3 Connect rebuilds its tunnel on wake, so
  threads start there without re-pairing.
- A live T3 thread counts as "in use" for the auto-poweroff guard and
  `beast-idle-alert` (`t3-live-threads`), so a running thread is never powered
  off. If the thread state can't be read, BeAsT counts as in use.
- One T3 server on BeAsT: the `t3code` unit. The desktop app there is only a
  client of it (local environment off, paired once), so BeAsT appears once in
  every T3 app, with the same threads at the desk and from the Mac.

## Consequences

- Starting work on BeAsT takes a `beast-wake` first (about 40 s).
- BeAsT powers off within an hour of its last thread, login, build or GPU job.
- `t3-live-threads` reads T3's state database for project ids; a T3 upgrade
  that changes that schema makes it fail, which keeps BeAsT up and shows as
  "T3 thread state unknown" in the guard's journal.
