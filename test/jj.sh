#!/usr/bin/env bash
# jj repos, colocated, not colocated (git data only in .jj/repo/store/git), and a
# `jj workspace add` workspace (no .git either): commits, uncommitted work, one commit, live
# refresh, and an MR (fake glab). Needs jj, plus what smoke.sh needs.
#   test/jj.sh            (KEEP=1 keeps the scratch dir)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
[[ -n ${KEEP:-} ]] || trap 'rm -rf "$tmp"' EXIT
export XDG_DATA_HOME=$tmp/data XDG_CACHE_HOME=$tmp/cache XDG_STATE_HOME=$tmp/state XDG_CONFIG_HOME=$tmp/config
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t JJ_USER=t JJ_EMAIL=t@t

# origin: main, and MR !7 (one commit on top)
git init -q -b main "$tmp/src"
cd "$tmp/src"
seq 1 10 | sed 's/^/x/' >f.txt
git add f.txt && git commit -qm base
base=$(git rev-parse HEAD)
git init -q --bare -b main "$tmp/origin.git"
git remote add origin "$tmp/origin.git"
git push -q origin main
git switch -qc mr && sed -i 's/^x5$/x50/' f.txt && git commit -qam "MR change"
head=$(git rev-parse HEAD)
git push -q origin HEAD:refs/merge-requests/7/head

mkdir -p "$tmp/bin" && ln -s "$here/fake-glab" "$tmp/bin/glab"
export PATH=$tmp/bin:$PATH GLAB_LOG=$tmp/glab.log MR_BASE=$base MR_HEAD=$head
touch "$GLAB_LOG"

status=0
for mode in colocate no-colocate workspace; do
	if [[ $mode == workspace ]]; then
		# a second working copy of the colocated clone: .jj only, no .git
		jj -R "$tmp/colocate" workspace add --name ws "$tmp/workspace" >/dev/null 2>&1
	else
		jj git clone --"$mode" "$tmp/origin.git" "$tmp/$mode" >/dev/null 2>&1
	fi
	cd "$tmp/$mode"
	jj new main -m A >/dev/null 2>&1 && sed -i 's/^x3$/x30/' f.txt
	jj new -m B >/dev/null 2>&1 && sed -i 's/^x7$/x70/' f.txt
	jj new >/dev/null 2>&1
	echo "== $mode"
	nvim --headless -u NONE -i NONE --cmd "set rtp^=$here/.." -c "luafile $here/jj.lua" f.txt || status=1
done

# a jj repo (no .git of its own) inside an unrelated git checkout is reviewed as itself
git init -q "$tmp/outer"
jj git clone --no-colocate "$tmp/origin.git" "$tmp/outer/inner" >/dev/null 2>&1
echo "== nested in git"
nvim --headless -u NONE -i NONE --cmd "set rtp^=$here/.." -c "lua local r = require('tuicr_review.git').root('$tmp/outer/inner'); io.stdout:write((r == '$tmp/outer/inner' and 'ok   ' or 'FAIL ') .. 'the jj repo, not the git checkout around it (' .. tostring(r) .. ')\n'); vim.cmd(r == '$tmp/outer/inner' and 'qa!' or 'cq!')" || status=1
exit $status
