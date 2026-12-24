# mc-aliases.zsh
# Michael's personal zsh aliases.
#
# Installed by linux/scripts/setup_new_host.sh as a symlink at
#   ~/.oh-my-zsh/custom/mc-aliases.zsh
# so that editing this file in the repo changes the aliases on every host that
# has the repo checked out. Oh My Zsh sources every *.zsh in $ZSH_CUSTOM.
#
# Not meant to be executed. Nothing here should call exit.
#
# Note: most docker and git shorthands (d, dps, g, ga, gd, gstat's cousins...)
# already come from the oh-my-zsh `docker` and `git` plugins. Only put things
# here that those plugins do not already provide, or that you want to override.

alias dockerkillall='docker kill $(docker ps -q)'
alias gstat='git status'
