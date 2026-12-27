alias e="cursor" # My current main editor
alias ai="cursor-agent --force"
alias ls='ls -GFh'
alias ll='ls -GFhl'
alias v="vim"
alias tmux="tmux -2"
alias pipupdate="su -c \"pip freeze --local | grep -v '^\-e' | cut -d = -f 1	| xargs -n1 pip install -U \" "
alias gc="git checkout"
alias gcam="git commit --amend --no-edit"
alias grb="git rebase -i --autosquash"
alias j="jj"
alias repo="gh repo view --web"
alias prs="gh pr list --web"
alias cpr="createpr"

# Tailscale exit node quick toggles (--accept-routes required to preserve non-default setting)
# Only where the tailscale CLI exists: nbookpro runs tailmux, whose
# `exit-node use` saves into its nix-managed config and breaks activation, so
# an exit node there is set in its tailmux config (exit_node) instead.
if (( $+commands[tailscale] )); then
  alias vpn-on='tailscale up --exit-node=rpi5 --accept-routes && echo "✅ Exit node enabled (via RPi5)"'
  alias vpn-off='tailscale up --exit-node= --accept-routes && echo "❌ Exit node disabled (direct internet)"'
  alias vpn-status='tailscale status | grep -E "(rpi5|exit node)" || echo "Exit node: disabled"'
fi

# Claude Code goes to Aperture through the ANTHROPIC_BASE_URL default of the Nix
# wrapper (home/claude.nix). `/remote-control` needs api.anthropic.com: use claude-direct.
#
# `claude()` used to pass --dangerously-skip-permissions, putting every session
# in bypassPermissions mode. Dropped — but NOT to hide the mode banner under the
# input box, which was the original theory and is wrong. That row is
# unconditional in a local interactive session: it renders on
# `etl = !!dne && qMS`, where dne is toolPermissionContext.mode and qMS is only
# "can this session change modes", and EVERY mode in the indicator table has a
# label, `default` included ("manual mode", colour inactive). So the mode cannot
# be un-shown, only re-labelled and re-coloured: bypassPermissions is red
# "bypass permissions", auto is yellow "auto mode", default is dim "manual mode".
# Nor does the row free a line — it is the shared footer that also carries the PR
# indicator and "? for shortcuts".
#
# What dropping the flag DOES buy is not running every session with permissions
# switched off wholesale. It is close to a no-op on prompting, because
# claude-settings.json already allows the whole tool surface
# (Bash/Read/Write/Edit/Glob/Grep/WebFetch/Task…), and the two gaps that would
# have started prompting were closed in the same commit: postgres_prod_ro +
# trusk-apis went into permissions.allow, and additionalDirectories/Read() gained
# their /Users/nsimon spellings so the transcript dirs resolve on darwin too.
#
# `cc`/`cr` never passed the flag, so they were already running this way.
# shift+tab still reaches bypass by hand when a session genuinely needs it.
cc() { claude --continue "$@"; }
cr() { claude --resume "$@"; }

# claude-local: Claude Code → oMLX on localhost:8000 (M3 Pro, MLX backend, Anthropic-native)
# Qwen3.6-27B-4bit (~15 GB resident, reasoning model — replies via reasoning_content).
# oMLX has its own admin auth; localhost verification is disabled (skip_api_key_verification=true),
# so ANTHROPIC_API_KEY is a placeholder.
alias claude-local='ANTHROPIC_BASE_URL=http://localhost:8000 ANTHROPIC_API_KEY=omlx-local ANTHROPIC_MODEL=Qwen3.6-27B-4bit command claude --dangerously-skip-permissions'

# claude-beast: Claude Code → Beast gemma4:e4b (RTX 3080 Ti) via litellm proxy (port 4001)
alias claude-beast='ANTHROPIC_BASE_URL=http://localhost:4001 ANTHROPIC_API_KEY=litellm-local ANTHROPIC_MODEL=gemma4:e4b command claude --dangerously-skip-permissions'

# claude-direct: CC → api.anthropic.com (no Aperture), where `/remote-control`
# works: Remote Control refuses any custom endpoint.
alias claude-direct='ANTHROPIC_BASE_URL=https://api.anthropic.com command claude --dangerously-skip-permissions'

# claude-asale: the session's models on Asale (tiny-llm-gate `anthropic.routes`),
# GPT-6 Luna unless CLAUDE_ASALE_TIER=sol|astra. Haiku side calls stay on Anthropic.
# At Aperture, not api.anthropic.com: there Claude Code sends `thread: continue`
# deltas, which Asale 400s from the second turn.
# ENABLE_TOOL_SEARCH: off api.anthropic.com every MCP schema goes inline (~570 KB/turn).
claude-asale() {
  local m=asale-${CLAUDE_ASALE_TIER:-luna}
  ANTHROPIC_BASE_URL=https://ai.gate-mintaka.ts.net \
  ENABLE_TOOL_SEARCH=true \
  ANTHROPIC_MODEL=$m \
  ANTHROPIC_DEFAULT_OPUS_MODEL=$m \
  ANTHROPIC_DEFAULT_SONNET_MODEL=$m \
    command claude "$@"
}

# pi: pi-coding-agent via Aperture → tiny-llm-gate → codex-proxy / beast Ollama.
# All routes go through https://ai.gate-mintaka.ts.net for observability.
# Pass any tlg model id as $1 to override the default, e.g.
#   pi                  → default (Qwen3.6-27B-4bit on Mac, gpt-5.6 elsewhere)
#   pi gemma4:e4b       → beast Ollama
#   pi gpt-5.6          → Codex subscription
# Defaults to local MLX on Mac, codex elsewhere. Override with --model:
#   pi "prompt"               → default model
#   pi --model gemma4:e4b "prompt"  → override model
#   pi --help / --resume      → flags just work
if [[ "$OSTYPE" == darwin* ]]; then
  pi() { command pi --provider aperture --model Qwen3.6-27B-4bit "$@"; }
else
  pi() { command pi --provider aperture --model gpt-5.6 "$@"; }
fi
