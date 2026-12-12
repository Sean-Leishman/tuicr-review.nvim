#!/usr/bin/env bash
# Headless smoke test: a scratch repo with two commits, the plugin driven through its Lua API,
# tuicr doing the storage and a fake glab standing in for GitLab. Run it after a tuicr bump.
#   test/smoke.sh            (needs nvim, git, jq, tuicr; KEEP=1 keeps the scratch dir)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
[[ -n ${KEEP:-} ]] || trap 'rm -rf "$tmp"' EXIT; echo "tmp: $tmp" >&2
export XDG_DATA_HOME=$tmp/data XDG_CACHE_HOME=$tmp/cache XDG_STATE_HOME=$tmp/state XDG_CONFIG_HOME=$tmp/config
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

repo=$tmp/repo
git init -q -b main "$repo"
cd "$repo"
for i in $(seq 1 20); do echo "local x$i = $i"; done > f.lua
git add f.lua && git commit -qm base
base=$(git rev-parse HEAD)
git init -q --bare "$tmp/origin.git"
git remote add origin "$tmp/origin.git"
git push -q origin main
git switch -qc feature
sed -i 's/^local x5 = 5$/local x5 = 50/; /^local x10 = 10$/a local y1 = 1\nlocal y2 = 2' f.lua
git commit -qam "B: change x5, add y"
printf 'return 1\n' > g.lua
sed -i 's/^local x15 = 15$/local x15 = 150/' f.lua
git add g.lua && git commit -qam "C: add g, change x15"
git push -q origin HEAD:refs/merge-requests/7/head

mkdir -p "$tmp/bin"
ln -s "$here/fake-glab" "$tmp/bin/glab"
# tuicr-popup stand-in: records how it was called, prints a prompt
printf '#!/bin/sh\necho "$@" >"$POPUP_ARGS"\necho prompt\n' >"$tmp/bin/tuicr-popup"
chmod +x "$tmp/bin/tuicr-popup"
export POPUP_ARGS=$tmp/popup.args
export PATH=$tmp/bin:$PATH GLAB_LOG=$tmp/glab.log MR_BASE=$base MR_HEAD=$(git rev-parse HEAD)
touch "$GLAB_LOG"

nvim --headless -u NONE -i NONE --cmd "set rtp^=$here/.." -c "luafile $here/smoke.lua" "$repo/f.lua"
