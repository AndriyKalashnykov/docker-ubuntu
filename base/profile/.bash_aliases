# Shared aliases (base/profile; every image). GNU coreutils flags: these images are
# Ubuntu, not macOS (BSD `ls -G` means "no group" on GNU), and --color=auto keeps
# escape codes out of pipes.
alias ls='ls -Fh --color=auto'
alias ll='ls -alFh --color=auto'
alias la='ls -Ah --color=auto'
alias l='ls -CFh --color=auto'
alias grep='grep --color=auto'
# sort by size, recursively
alias lssr='du -ah . | grep -v "/$" | sort -rh'

alias k=kubectl
