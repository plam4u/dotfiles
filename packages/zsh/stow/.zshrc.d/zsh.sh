setopt autocd

alias ..="\cd .."
alias ...="\cd ../.."
alias ....="\cd ../../.."
alias .....="\cd ../../../.."
alias ......="\cd ../../../../.."
alias /="\cd /"
alias ~="\cd ~"
alias -- -="cd -"
alias soz="source ~/.zshrc"

alias d=date
alias vf="fzf --bind 'enter:become(vim {})'"

# Alt-Z to foreground
bindkey -s '^[z' 'fg\n'
