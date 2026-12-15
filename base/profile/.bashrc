# ~/.bashrc: executed by bash(1) for non-login shells.
# see /usr/share/doc/bash/examples/startup-files (in the package bash-doc)
# for examples

# If not running interactively, don't do anything
case $- in
    *i*) ;;
      *) return;;
esac

# don't put duplicate lines or lines starting with space in the history.
# See bash(1) for more options
HISTCONTROL=ignoreboth

# append to the history file, don't overwrite it
shopt -s histappend

# for setting history length see HISTSIZE and HISTFILESIZE in bash(1)
HISTSIZE=1000
HISTFILESIZE=2000

# check the window size after each command and, if necessary,
# update the values of LINES and COLUMNS.
shopt -s checkwinsize

# If set, the pattern "**" used in a pathname expansion context will
# match all files and zero or more directories and subdirectories.
#shopt -s globstar

# make less more friendly for non-text input files, see lesspipe(1)
[ -x /usr/bin/lesspipe ] && eval "$(SHELL=/bin/sh lesspipe)"

# set variable identifying the chroot you work in (used in the prompt below)
if [ -z "${debian_chroot:-}" ] && [ -r /etc/debian_chroot ]; then
    debian_chroot=$(cat /etc/debian_chroot)
fi

# set a fancy prompt (non-color, unless we know we "want" color)
case "$TERM" in
    xterm-color|*-256color) color_prompt=yes;;
esac

# uncomment for a colored prompt, if the terminal has the capability; turned
# off by default to not distract the user: the focus in a terminal window
# should be on the output of commands, not on the prompt
force_color_prompt=yes

if [ -n "$force_color_prompt" ]; then
    if [ -x /usr/bin/tput ] && tput setaf 1 >&/dev/null; then
	# We have color support; assume it's compliant with Ecma-48
	# (ISO/IEC-6429). (Lack of such support is extremely rare, and such
	# a case would tend to support setf rather than setaf.)
	color_prompt=yes
    else
	color_prompt=
    fi
fi

if [ "$color_prompt" = yes ]; then
    PS1='${debian_chroot:+($debian_chroot)}\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
else
    PS1='${debian_chroot:+($debian_chroot)}\u@\h:\w\$ '
fi
unset color_prompt force_color_prompt

# If this is an xterm set the title to user@host:dir
case "$TERM" in
xterm*|rxvt*)
    PS1="\[\e]0;${debian_chroot:+($debian_chroot)}\u@\h: \w\a\]$PS1"
    ;;
*)
    ;;
esac

# enable color support of ls and also add handy aliases
if [ -x /usr/bin/dircolors ]; then
    test -r ~/.dircolors && eval "$(dircolors -b ~/.dircolors)" || eval "$(dircolors -b)"
    alias ls='ls --color=auto'
    #alias dir='dir --color=auto'
    #alias vdir='vdir --color=auto'

    alias grep='grep --color=auto'
    alias fgrep='fgrep --color=auto'
    alias egrep='egrep --color=auto'
fi

# colored GCC warnings and errors
#export GCC_COLORS='error=01;31:warning=01;35:note=01;36:caret=01;32:locus=01:quote=01'

# some more ls aliases
alias ll='ls -alF'
alias la='ls -A'
alias l='ls -CF'

# Add an "alert" alias for long running commands.  Use like so:
#   sleep 10; alert
alias alert='notify-send --urgency=low -i "$([ $? = 0 ] && echo terminal || echo error)" "$(history|tail -n1|sed -e '\''s/^\s*[0-9]\+\s*//;s/[;&|]\s*alert$//'\'')"'

# Alias definitions.
# You may want to put all your additions into a separate file like
# ~/.bash_aliases, instead of adding them here directly.
# See /usr/share/doc/bash-doc/examples in the bash-doc package.

if [ -f ~/.bash_aliases ]; then
    . ~/.bash_aliases
fi

# enable programmable completion features (you don't need to enable
# this, if it's already enabled in /etc/bash.bashrc and /etc/profile
# sources /etc/bash.bashrc).
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi

# ---------------------------------------------------------------------------
# docker-ubuntu shared profile (base/profile; every image inherits it).
# Everything below runs in INTERACTIVE shells only (the skel `return` above).
# Layer rule: a setting that `docker run IMG cmd` needs belongs in the image ENV,
# per-person/secret setup in scripts/setup-credentials.sh at runtime, per-tool defaults in that
# tool's config file. This file holds what a human at a prompt needs.
# ---------------------------------------------------------------------------

# Keep the client's TERM (tmux, screen, dumb); only fall back when unset.
export TERM="${TERM:-xterm-256color}"

# gpg homedir on the tmpfs, when the entrypoint's setup created it (a `docker exec`
# shell does not inherit the entrypoint's environment).
# defence in depth: unreachable from another uid while the setup gate holds (RT is 0700, ours); no smoke leg exercises it
if [ ! -L /run/docker-ubuntu ] && [ -O /run/docker-ubuntu ] \
   && [ ! -L /run/docker-ubuntu/gnupg ] && [ -d /run/docker-ubuntu/gnupg ] && [ -O /run/docker-ubuntu/gnupg ]; then
    export GNUPGHOME=/run/docker-ubuntu/gnupg
fi
# gpg pinentry on the current terminal (only meaningful with a TTY).
if [ -t 0 ]; then
    GPG_TTY="$(tty)"
    export GPG_TTY
fi

# mise: tools on PATH with their env (JAVA_HOME, GOROOT, ...). Inside this file,
# not appended by the Dockerfile, so a variant that replaces this file must
# carry it on purpose (scripts/smoke-image.sh fails an interactive shell without it).
if command -v mise >/dev/null 2>&1; then
    eval "$(mise activate bash)"
fi

# kubectl completion, also for the `k` alias (.bash_aliases).
if command -v kubectl >/dev/null 2>&1; then
    # shellcheck disable=SC1090
    source <(kubectl completion bash)
    complete -o default -F __start_kubectl k
fi

# Colors: vivid (mise-pinned) theme when available; skel's dircolors otherwise.
if command -v vivid >/dev/null 2>&1; then
    LS_COLORS="$(vivid generate snazzy 2>/dev/null)" && export LS_COLORS
fi

# Optional git prompt / kubectl aliases if the user installs them in $HOME.
if [ -f "$HOME/.bash-git-prompt/gitprompt.sh" ]; then
    # shellcheck disable=SC2034  # read by the sourced gitprompt.sh
    GIT_PROMPT_ONLY_IN_REPO=1
    # shellcheck disable=SC2034
    GIT_PROMPT_THEME=Single_line_username_repo
    # shellcheck disable=SC1091
    source "$HOME/.bash-git-prompt/gitprompt.sh"
fi
# shellcheck disable=SC1091
[ -f "$HOME/.kubectl-aliases/.kubectl_aliases" ] && source "$HOME/.kubectl-aliases/.kubectl_aliases"

# ssh-agent, only when none is forwarded from the host: ONE agent per container on
# a fixed socket, reused by every shell and never killed from here (a nested shell
# must not kill its parent's agent). The keys setup-credentials.sh installed are
# added to THIS agent once (a passphrase key prompts only on a TTY), so the
# passphrase is asked once per container. A forwarded host agent is never written to.
_local_sock="$HOME/.ssh/agent.sock"
if [ -z "${SSH_AUTH_SOCK:-}" ]; then
    mkdir -p "$HOME/.ssh"
    # `ssh-add -l` exits 0 (keys), 1 (no keys) or 2 (no agent on the socket).
    SSH_AUTH_SOCK="$_local_sock" ssh-add -l >/dev/null 2>&1
    if [ $? -eq 2 ]; then
        rm -f "$_local_sock"
        ssh-agent -a "$_local_sock" >/dev/null 2>&1
    fi
    export SSH_AUTH_SOCK="$_local_sock"
fi
if [ -t 0 ] && [ "$SSH_AUTH_SOCK" = "$_local_sock" ]; then
    for _k in /run/docker-ubuntu/ssh/id_ed25519 /run/docker-ubuntu/ssh/id_ecdsa /run/docker-ubuntu/ssh/id_rsa; do
        # Only a key file that is ours and not a symlink.
        # defence in depth: unreachable from another uid while the setup gate holds (RT is 0700, ours); no smoke leg exercises it
        [ -f "$_k" ] && [ ! -L "$_k" ] && [ -O "$_k" ] || continue
        _fp="$(ssh-keygen -lf "$_k" 2>/dev/null | awk '{print $2}')"
        if [ -n "$_fp" ] && ! ssh-add -l 2>/dev/null | grep -F "$_fp" >/dev/null; then
            ssh-add "$_k" 2>/dev/null
        fi
    done
    unset _k _fp
fi
unset _local_sock

# Per-image additions (go/java/dotnet/... profile/.bashrc.d/<img>.sh), last so
# they can override anything above.
for _f in "$HOME"/.bashrc.d/*.sh; do
    # shellcheck disable=SC1090
    [ -r "$_f" ] && . "$_f"
done
unset _f
