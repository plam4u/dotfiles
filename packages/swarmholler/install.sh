#!/usr/bin/env bash

set -e

command -v git >/dev/null || brew install git
command -v curl >/dev/null || brew install curl
command -v aria2c >/dev/null || brew install aria2
command -v python3.13 >/dev/null || brew install python@3.13

app="$HOME/.local/share/swarmholler"
mkdir -p "$HOME/.local/bin" "$HOME/.local/share"
if [[ ! -d "$app/.git" ]]; then
    git clone --depth 1 https://github.com/emberian/swarmholler.git "$app"
fi

(
    cd "$app"
    [[ -x .venv/bin/python ]] || python3.13 -m venv .venv
    .venv/bin/python -m pip install duckdb==2.0.1

    if [[ ! -s releases.db ]]; then
        .venv/bin/python aa_sync.py bootstrap
    fi
    if [[ ! -s swarmholler.db || ! -s releases.db ]]; then
        .venv/bin/python fetch.py
    fi
    if [[ ! -s swarmholler.db ]]; then
        .venv/bin/python build.py
    fi
    if [[ ! -s releases.db ]]; then
        .venv/bin/python map_torrents.py aa-index/torrents.json
    fi
)

cat > "$app/run.sh" <<'RUN'
#!/usr/bin/env bash
app="$HOME/.local/share/swarmholler"
exec "$app/.venv/bin/python" "$app/swarmholler" "$@"
RUN
chmod +x "$app/run.sh"
ln -sfn "$app/run.sh" "$HOME/.local/bin/swarmholler"
