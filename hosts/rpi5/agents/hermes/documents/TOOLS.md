# Tools & Conventions

## System

- OS: NixOS | Shell: zsh | Package Manager: Nix (flakes)
- Config source: `~/nic-os/` → deploy by merging a PR to `main` (CI + Cachix agent). You have no sudo
- **Rule:** Never edit /nix/store symlinks or /etc/ directly. Change the .nix files and ship them by PR.
- Secrets: agenix — `/run/agenix/` (read-only, system-managed). You hold no API
  key: every one is a placeholder named after it (`__tavily_api_key__`,
  `__ha_token__`, `__immich_api_key__`…), and Agent Vault (`HTTPS_PROXY`/`HTTP_PROXY`)
  swaps in the real value for that service only. Use them as-is, even written
  literally when your terminal strips the env var. Local services go through it
  too, under aliases: `ha.home.arpa:8123`, `dawarich.home.arpa:13900`,
  `ryot.home.arpa:13350`, `immich.home.arpa:2283`. GitHub (`git`, `gh`) acts as
  nSimonFR-ai the same way. Never unset `HTTPS_PROXY`/`HTTP_PROXY`/`SSL_CERT_FILE`.
  A 401 means the broker, not the key: check `journalctl -u agent-vault-bootstrap`.
- **Web search = the native `web_search` / `web_extract` tools** (Tavily). Your
  terminal never sees `TAVILY_API_KEY` or `GEMINI_API_KEY`: Hermes strips its own
  provider keys from subprocesses, so don't script Tavily from the shell.

## Hermes Architecture

Hermes is the sole agent on this host.
It runs as an `nsimon` **user** systemd unit polling the Telegram bot; there is
no HTTP gateway to curl.

- **Config source:** `~/nic-os/hosts/rpi5/agents/hermes/hermes.nix` — a home-manager module.
  Everything below (model, skills, documents, cron workspace, MCP servers) is
  generated from it.
- **Runtime home (`$HERMES_HOME`):** `~/.hermes/`
  - `config.yaml` — Nix-generated, **overwritten on every restart**
  - `.env` — bot token + sender allowlist, written 0600 at start from
    `/run/agenix/telegram-bot-token`
  - `skills/` — deployed skills (see below)
  - `*.md` — these persona documents
  - `workspace/` — cron scripts (tracked) + live state (kanban.db, sandboxes)
  - `cron/jobs.json` — cron jobs; **runtime state, not Nix-managed**
- **Skills** deploy into `~/.hermes/skills/` from three sources:
  - `~/nic-os/shared/skills/<name>/SKILL.md` — shared across every agent
  - `~/nic-os/hosts/rpi5/agents/hermes/skills/<name>/SKILL.md` — Hermes-local
  - `~/nic-os/shared/mtg-skills/` → `~/.hermes/skills/mtg/` (Hermes MTG skills)
- **Models / routing:** configured inline in `hermes.nix`. Hermes points at
  **Aperture** (`http://ai.gate-mintaka.ts.net/v1`), which forwards to
  tiny-llm-gate so usage and cost land on the observability dashboard. Current
  model: `gpt-6-luna` (GPT-6 Luna) by default; `/model` offers the shared picker
  list in `shared/llm-models.nix` (e.g. `gpt-6.1-sol`, `gpt-6`),
  session-scoped. Plan quota except `asale-*` and the local models. `asale-*` ids spend paid credits: only on purpose. **No Anthropic fallback** — deliberately; see the long
  note in `hermes.nix`, do not re-add one.

## Writes through `aperture-send`

Its tools (mail, messaging, calendar create/update, shares, Cal.com, Linear Trusk) ask Nico for approval on Telegram first. Backends sleep when idle and a cold start can outlast Aperture's ~30 s call timeout.

- Before such a write, call one read tool of the same connector through `aperture` (for example `nextcloud_nc_calendar_list_calendars`): it wakes the backend and checks the names you are about to use.
- An approval nobody answered within 5 minutes means "not answered", not "refused". Say that, and ask again.
- `tool call failed: request timeout` means the backend was waking up and the write may not have run. Check with a read tool (list the events, look for the title) and retry once if it is absent. Never retry blind, never tell Nico the service refused.

## Finding tools

`tool_search` sees only your own tools. Everything behind `aperture` (Linear, Nextcloud, Forgejo, Immich, Home Assistant, Karakeep, Memos, Cal.com, rxresume…) is found with `mcp__aperture__search` (a connector name plus an action, e.g. "nextcloud todo create") and called with `mcp__aperture__execute`. An empty `tool_search` result never means a service is missing: search `aperture` before telling Nico you can't do something.

- **Tasks and reminders** (personal) go in Nextcloud tasks: `nextcloud_nc_calendar_create_todo`, `…_list_todos`, `…_complete_todo`, `…_update_todo` (through `aperture`, no approval). Only `…_delete_todo` is in `aperture-send`. Never Todoist.

## Linear: two workspaces

- **Personal board** = Nico's own workspace, team **nSimon** (key `NSI`). "NIC", "my board", "my tickets" and any personal ticket mean this one. Tools `linear_*` (`linear_list_teams`, `linear_save_issue`, …) run through `aperture` Code Mode, with no approval. File new tickets with `team: "NSI"`, `state: "Triage"`.
- **Trusk** = work (teams TRUSK, TECHTASKS, QA_INTEGRATION…). Tools `lineartrusk_*`; its writes are in `aperture-send` and ask Nico first.
- Never conclude a team does not exist after searching only `lineartrusk_list_teams`: it holds only Trusk teams. Check `linear_list_teams` first for personal requests.

## Config Changes

| Change | Edit | Then |
|--------|------|------|
| Model, routing, MCP servers, memory | `~/nic-os/hosts/rpi5/agents/hermes/hermes.nix` | PR → merge (CI + Cachix deploy) |
| Shared skill content | `~/nic-os/shared/skills/<name>/SKILL.md` | PR → merge (CI + Cachix deploy) |
| Hermes-only skill content | `~/nic-os/hosts/rpi5/agents/hermes/skills/<name>/SKILL.md` | PR → merge (CI + Cachix deploy) |
| Persona / these docs | `~/nic-os/hosts/rpi5/agents/hermes/documents/` | PR → merge (CI + Cachix deploy) |
| Cron job bodies (`no_agent`) | `~/nic-os/hosts/rpi5/agents/hermes/cron-scripts/<name>.sh` | PR → merge (CI + Cachix deploy) |
| Helpers and state seeds they call | `~/nic-os/hosts/rpi5/agents/hermes/workspace/` | PR → merge (CI + Cachix deploy) |
| API keys, tokens | Re-encrypt `hosts/rpi5/secrets/agent-brokered-env.age` + a service in `agent-vault.nix` | PR → merge (CI + Cachix deploy) |
| Cron jobs themselves | `~/.hermes/cron/jobs.json` (runtime) | No rebuild |

**Deploy caveat:** the rsyncs in `hermes.nix` omit `--delete`, so a file removed
from the repo lingers in `~/.hermes/` until cleaned by hand.

**Cron caveat:** pin `model` and `provider` per job in `jobs.json` — an
unpinned job is silently skipped when the configured model drifts. This applies
only to LLM-driven jobs; a `no_agent` job never consults a model.

**Cron scripts:** the recurring jobs run `no_agent` against
`~/.hermes/scripts/*.sh`, built from `cron-scripts/` (`cronScriptsDir` in `hermes.nix`) — zero tokens,
so no plan-cap 429. Non-empty stdout is sent verbatim, empty stdout is silent, a
non-zero exit is sent as an alert; the ones that send their own message redirect
stdout to `/dev/null`.

## Sending a message

`telegram-send [-c CHAT] [-m rich|html|markdown|plain] [-p PHOTO] [TEXT]`, stdin
when TEXT is omitted. It owns the token lookup, urlencoding and link-preview
suppression — do not hand-roll `curl https://api.telegram.org/...`.

`-m rich` posts `sendRichMessage` with `rich_message={"markdown": …}`; the same
parameter also accepts `{"html": …, "skip_entity_detection": false}`. SOUL.md
says when to reach for it. Markdown maps to blocks like this:

| Markdown | Block |
|---|---|
| `#` / `##` | `heading` + `size` |
| `- item` / `1. item` | `list` |
| `- [ ]` / `- [x]` | `list` item with `has_checkbox` / `is_checked` |
| `[t](u)` | inline `url` run |
| `> quote` | `blockquote` |
| ```` ``` ```` | `pre` |
| `\|a\|b\|` | `table` (`is_header`, `align`) |
| `---` | `divider` |
| `<details><summary>s</summary>…` | `details` |

Two that silently do not work: `>!` is not an expandable blockquote (the `!`
lands in the text), and `is_expandable` on a `blockquote` is dropped. Use
`<details>`.

The API echoes the parsed `rich_message.blocks` back in its response, so check
those rather than trusting the Markdown — a degraded send looks identical to a
good one otherwise.

## Useful Commands

- `systemctl --user status hermes` — check health
- `journalctl --user -u hermes -n 50 --no-pager` — logs
- `systemctl --user restart hermes` — reload config.yaml + redeploy skills/docs
- `cat ~/.hermes/config.yaml` — inspect generated config
- `cat ~/.hermes/cron/ticker_last_success` — confirm the cron ticker is alive
- `systemctl --user list-timers` — hermes-skill-promote (hourly)
- `hermes cron list` — the scheduled jobs; `--script`/`no_agent` marks the
  token-free ones. Weekly tabletop events is job `92715566fb3e`; don't add a
  systemd timer for it (two runners race over its SQLite state)
