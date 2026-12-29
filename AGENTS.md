# nic-os

## Comments

Keep them short. A comment earns its place by recording what the code cannot say:
a constraint, a measured value, a thing that was tried and failed. Prefer 2–4 lines
over a paragraph, and no comment at all over one that restates the code.

Do **not** write the reasoning that led to the change — no rejected alternatives,
no "the trap is", no narration of the debugging. That belongs in the commit message
and the PR, which is where it stays searchable without being re-read on every visit
to the file.

---

Author commits, pushes and PRs as **nSimonFR-ai**, never nSimonFR. A PR merges once
the required CI checks and its `review-gate` status (`.github/workflows/review-gate.yml`)
are green: Nico approved its head (a push voids it). Only Renovate's App bypasses it; nSimonFR-ai
can't merge without it. The T3 thread that linked the PR gets his approval as an `Approved:`
message (`hosts/rpi5/agents/pr-approval-relay.nix`).

On rpi5, git and gh reach GitHub through OneCLI, which attaches nSimonFR-ai's
token (`hosts/rpi5/security/onecli.nix`): plain `git push` / `gh pr create` already act as
nSimonFR-ai, and `gh auth token` prints a placeholder. Elsewhere:

- commit — `git -c user.name="nSimonFR-ai" commit …`
- push — `./scripts/push-ai` (takes any `git push` args)
- PR — `GH_TOKEN=$(gh auth token --user "$(gh auth status 2>&1 | grep -oiE 'nSimonFR-ai([[:space:]]|$)' | head -1 | tr -d '[:space:]')") gh pr create …`
  (per-command, keeps nSimonFR active for merging)

`--user` matches gh's `hosts.yml` key exactly, case included, and gh stores whatever
spelling the account was logged in with. A miss mints an empty token and `gh pr create`
silently falls back to the active account, so the lookup is case-insensitive (as in `push-ai`).

**Always print the PR's full URL** in the reply that touched it — created, pushed to,
retitled, commented on, merged. `#638` is not a link, and the number alone is a search.
Before opening a PR, check whether the branch already has one (`gh pr list --head
<branch>`) and update that instead of opening a second.

**A merge is not the end: babysit the deploy.** A T3 PR watch never wakes on the merge
nor on the deploy workflows, so once checks pass, run `./scripts/wait-deploy <pr>` in the
background and wait on it. It covers rpi5 and nBookPro, and re-runs a deploy no runner
picked up. When it exits, check the change live, then report.

## Format & lint

Run `nix fmt` before committing: nixfmt, statix, deadnix, ruff and shellcheck/shfmt
(`treefmt.nix`). CI's `scripts` job builds every `checks.x86_64-linux`, `formatting`
included, so an unformatted file or a new finding fails the PR.

## Never evaluate the rpi5 system on rpi5

No `nix eval`/`nix build` of `nixosConfigurations.rpi5`, no `nix flake check`, no
`nixos-rebuild` on the Pi: one evaluation takes 300–750 MiB on a 3.9 GB box that is
already full, and it has stalled memory into watchdog resets (2026-11-11, 2026-11-12).
CI evaluates and builds every PR; push and read its result. `nix fmt` and the
`nicos-scripts` pytest run are fine.

## Logs on rpi5

`journalctl --namespace=apps -u <unit>` reads a few app units without root (list:
`hosts/rpi5/security/app-logs.nix`). Lines that hold a credential are never stored. Any
other system unit needs root.

## rpi5 layout

A new rpi5 service goes in `hosts/rpi5/<domain>/<name>.nix` plus one line in that
domain's `default.nix` — never at the top of `hosts/rpi5/`. Domains and the rule:
`docs/adr/0009-rpi5-modules-grouped-by-domain.md`.

## Home Assistant config

An automation an agent writes goes in `hosts/rpi5/home-assistant/automations/<topic>.yaml`,
never through HA's config API or editor: those land in the unversioned
`/var/lib/hass/automations.yaml` and a rebuilt HA loses them silently. Moving one
from the UI keeps its `id`, then delete the UI copy after the deploy. Same for
dashboards (`dashboards/`). What only the UI can hold (config entries, Telegram
allowed chats) gets a comment in the YAML that relies on it.

## Agent skills

A skill is a **directory** — `SKILL.md` plus whatever it needs at runtime (`assets/`,
`references/`, `scripts/`); all of it ships via `shared/skill-tree.nix`.

- new skill → **`shared/skills/<name>/`**: `home/claude.nix` auto-discovers it — add the
  dir and commit, no `claude.nix` edit. Never loose files in `~/.claude/skills/`
  (unmanaged).
- slash command too? add the name to `claudeSlashCommandSkills`.
- Claude-only (e.g. `telegram`) → `home/claude-skills/<name>/`, also auto-discovered.
- **`shared/mtg-skills/`** is deliberately NOT auto-discovered: those belong only to
  Hermes' `~/.hermes/skills/mtg/`. Enforced — `hermes-skill-promote`'s exclusion set
  comes from `hermes.nix`'s `skillLineages`.

## Pinned dependencies

A tagged GitHub source is a `flake = false` input read through `pkgs/pins.nix`
(version = tag, hash in `flake.lock`), not a `fetchFromGitHub`: `pkgs/README.md`,
"Source from a tag". Any other new `fetch*`/`pullImage` under `pkgs/` or `hosts/`
needs a `# renovate:` marker or `# no-renovate: <reason>` (the `hashes` check
fails otherwise): "Tracking a pin with Renovate".

Need a newer nixpkgs package? Move the pin, don't override: if `nixpkgs` (26.11) or
`nixpkgs-unstable` has the version, bump that input (`nix flake update <input>`) and
take the package from it (`pkgs.unstablePkgs.<pkg>` or `inherit (unstablePkgs) <pkg>`
in `hosts/rpi5/overlays.nix`). A version `overrideAttrs` is only for a version no pin
carries yet, marked `# no-renovate: temporary …` with the pin that makes it go away;
on each pin bump, drop the ones it now covers. A library stays on its tree's version
(an unstable lib under stable consumers is an ABI mix): backport it on stable instead.

## Python scripts

Never inline logic in a `.nix` string, and never wire a loose
`${pkgs.python3}/bin/python3 ${./scripts/foo.py}` — a bare store file has no importable
sibling, so it can't share helpers or be tested.

Every system-invoked Python script lives in the **`nicos-scripts`** package
(`hosts/rpi5/scripts/lib/`, built by `pkgs/services/nicos-scripts.nix`);
`hosts/rpi5/scripts/` and `home/scripts/` hold only shell.

- shared helpers in `nicos_scripts/` (`logs`, `httpjson`, `state`, `secrets`, `pg`, `ryot`);
- one module per script under `nicos_scripts/<area>/` + a `[project.scripts]` entry in
  `pyproject.toml`; units call `${pkgs.nicos-scripts}/bin/<name>`;
- no env read at import — freeze `Config.from_env(env)` in `main()`, and give every I/O
  call an injectable seam (`opener=`, `run=`, `log=`, `sleep=`). `pythonImportsCheck`
  catches a module-level `os.environ[...]`/`connect()` at build time, not in the timer;
- destructive defaults to the SAFE value (`dry_run=True`) — a Config built with no env
  cannot write;
- tests in `tests/`, run in `checkPhase`: `nix build .#checks.aarch64-linux.nicos-scripts`.
  In-tree: `nix develop`, then `cd hosts/rpi5/scripts/lib && pytest`.

Exception: `hosts/rpi5/agents/hermes/skills/*/scripts/*.py` are invoked **by the model** at the
path each SKILL.md documents, so their interface is already a hand-runnable argv. Leave
them there.

Shell: prefer `writeShellApplication` (runs shellcheck) over `writeShellScript`.

<!-- entire-agent:begin -->
Read .entire/agent-guide.md for this repository's workflow, source inspection, and verification guidance.
@.entire/agent-guide.md
<!-- entire-agent:end -->
