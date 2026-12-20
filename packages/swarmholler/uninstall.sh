#!/usr/bin/env bash

if [[ "$(readlink "$HOME/.local/bin/swarmholler")" == "$HOME/.local/share/swarmholler/run.sh" ]]; then
    unlink "$HOME/.local/bin/swarmholler"
fi
echo "Kept Swarmholler and its data in ~/.local/share/swarmholler"
