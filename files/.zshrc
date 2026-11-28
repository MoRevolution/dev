# History
HISTSIZE=10000
SAVEHIST=10000
HISTFILE=~/.zsh_history
setopt HIST_IGNORE_ALL_DUPS HIST_IGNORE_SPACE SHARE_HISTORY

bindkey -e

alias cat='bat --paging=never'
alias ls='ls --color=auto'
alias ll='ls -la'
alias la='ls -A'
alias l='ls -CF'

if [[ -n "$WSL_DISTRO_NAME" ]]; then
  alias copy='copy.exe'
  # Share zoxide's database with the Windows side.
  export _ZO_DATA_DIR=/mnt/c/Users/MoRevolution/.zoxide_wsl.db
fi

# fnm - must be initialized before use
FNM_PATH="$HOME/.local/share/fnm"
if [ -d "$FNM_PATH" ]; then
  export PATH="$FNM_PATH:$PATH"
  eval "`fnm env`"
  eval "$(fnm env --use-on-cd)"
fi

# zoxide
eval "$(zoxide init zsh)"

# fzf - use init instead of --zsh if that option doesn't exist
if command -v fzf >/dev/null 2>&1; then
  eval "$(fzf --zsh 2>/dev/null || fzf-completion -zsh; fzf-key-bindings 2>/dev/null)"
fi

# History settings
HISTSIZE=10000
SAVEHIST=10000
HISTFILE=~/.zsh_history
setopt HIST_IGNORE_DUPS
setopt HIST_IGNORE_SPACE
setopt SHARE_HISTORY

# Functions
# Run this repo's setup.nu from anywhere (~/.zshrc is a symlink into the repo)
dev() {
    local setup="${${:-$HOME/.zshrc}:A:h:h}/setup.nu"
    # bare `dev` shows help; `dev all` runs everything
    (( $# == 0 )) && set -- --help
    if (( ${@[(I)(-h|--help)]} )); then
        # drop the Command Type / Input/output types footer from nushell's help page
        FORCE_COLOR=1 nu "$setup" "$@" | sed '/Command Type/,$d' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
    else
        nu "$setup" "$@"
    fi
}

mkcd() {
    mkdir -p "$1" && cd "$1"
}

fdz() {
    local path=$(fd --color=never --type f "$1" 2>/dev/null | head -1)
    if [[ -z "$path" ]]; then
        echo "File not found."
        return 1
    fi
    z "$(dirname "$path")"
}

pubip() {
    curl -s http://ifconfig.me/ip
}

ccr(){
    # comile and run c
	cc "$1" -o "$1%.c" "${@:2}"  &&  ./"$1%.c"
}

if [[ -d "/home/linuxbrew/.linuxbrew" ]]; then
    eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
elif [[ -d "/opt/homebrew" ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# Robbyrussell-style prompt (overrides Zim's asciiship)
# Arrow is green on success, red on failure. Shows git branch if in repo.
_git_prompt_info() {
  local branch=$(git symbolic-ref --short HEAD 2>/dev/null)
  [[ -n "$branch" ]] || return
  local dirty=""
  [[ -n $(git status --porcelain 2>/dev/null) ]] && dirty=" %F{yellow}✗%f"
  echo " %F{blue}git:(%F{red}${branch}%F{blue})%f${dirty}"
}
setopt PROMPT_SUBST
PROMPT='%(?:%F{green}➜:%F{red}➜)%f %F{cyan}%c%f$(_git_prompt_info) '
# Docker Desktop CLI (user install, no /usr/local/bin symlinks)
export PATH="$HOME/.docker/bin:$PATH"
# uv tools, pdfpad
export PATH="$HOME/.local/bin:$PATH"

# Opt-in: run the opencode TUI through TFormula for LaTeX rendering.
# Plain `opencode` stays unwrapped (TFormula misreads $VAR ... $VAR in code as math).
ocm() {
  tformula --stability-ms 0 -- opencode "$@"
}
