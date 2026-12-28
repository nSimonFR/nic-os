export TERM=xterm-256color
export EDITOR='vim'

export GPG_TTY=$(tty)
export LC_COLLATE=C
export LC_ALL=en_US.UTF-8
export LANG=en_US.UTF-8

export PAGER='less'
export LESS='--ignore-case --raw-control-chars'

export HUSKY=0
export HUSKY_SKIP_HOOKS=1

export CLICOLOR=1
export LSCOLORS=Gxfxcxdxbxegedabagacad
export GREP_OPTIONS='--color=auto'
export GREP_COLOR='3;33'

export ZSH_AUTOSUGGEST_BUFFER_MAX_SIZE=50
export ZSH_AUTOSUGGEST_MANUAL_REBIND=1

export AUTO_NOTIFY_THRESHOLD=60
export AUTO_NOTIFY_EXPIRE_TIME=5000

export USE_GKE_GCLOUD_AUTH_PLUGIN=True

# home-manager packages are not added here: `home.sessionPath` (home/default.nix) puts
# both HM profiles on PATH, `home.profileDirectory` first. Prepending the standalone
# profile again would make a stale `home-manager switch` win under the NixOS module.

# Mac-OS specific so path will be ignored on other systems
export PATH=/opt/homebrew/bin:$PATH
