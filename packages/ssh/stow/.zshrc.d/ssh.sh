export SSH_AUTH_SOCK="$(launchctl print gui/$(id -u) | awk '$1=="SSH_AUTH_SOCK" {print $3; exit}')"
