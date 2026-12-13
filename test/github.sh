#!/usr/bin/env bash
# Headless test of the GitHub side: PR #1 of a scratch repo whose remote reads as github.com
# (so the plugin picks GitHub) but fetches from a local bare repo, and a fake gh.
#   test/github.sh           (needs nvim, git, jq, tuicr; KEEP=1 keeps the scratch dir)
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
git remote add origin https://github.com/o/r.git
git config "url.$tmp/origin.git.insteadOf" https://github.com/o/r.git
git push -q origin main
git switch -qc feature
sed -i 's/^local x5 = 5$/local x5 = 50/; /^local x10 = 10$/a local y1 = 1\nlocal y2 = 2' f.lua
git commit -qam "B: change x5, add y"
printf 'return 1\n' > g.lua
sed -i 's/^local x15 = 15$/local x15 = 150/' f.lua
git add g.lua && git commit -qam "C: add g, change x15"
git push -q origin HEAD:refs/pull/1/head

mkdir -p "$tmp/bin" "$tmp/gh"
ln -s "$here/fake-gh" "$tmp/bin/gh"
export PATH=$tmp/bin:$PATH GH_LOG=$tmp/gh.log GH_STATE=$tmp/gh
export PR_BASE=$base PR_FIRST=$(git rev-parse HEAD~1) PR_HEAD=$(git rev-parse HEAD)
touch "$GH_LOG"

nvim --headless -u NONE -i NONE --cmd "set rtp^=$here/.." -c "luafile $here/github.lua" "$repo/f.lua"
