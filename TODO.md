# tuicr review plugin TODO

Ordered roughly by what unblocks the rest. Tick items off in the commit that does them.
Written 2026-12-07 against another checkout (tuicr 0.28 store model); notes say where this
copy (tuicr 0.30, sessions by path) differs.

## 1. Read-only review buffers, tuicr-style keys

- [x] Both diff buffers non-editable: `nomodifiable` plus blocked insert/change/replace/paste
  keys, only while you are in a review window (WinEnter/WinLeave), so the real file stays
  editable elsewhere. Motions, search, folds and LSP stay.
- [x] tuicr's keymap captured from tuicr 0.30's `src/input/keybindings.rs` and help popup (the
  dotfiles `tuicr/config.toml` only sets the theme): `c` line, `C` file, `;c` review comment,
  `dd` delete, `r` reviewed, `m`/`M` comments, `}`/`{` files, `)`/`(` commits, `Tab` focus, `?` help.
- [x] Single-key comment `c` (normal and visual), and the other keys above.
- [x] Buffer-local maps only, set when you enter a review window and removed when you leave;
  a buffer's own earlier maps are put back.
- [x] `<leader>` maps kept as an opt-out alias set (`setup({ leader = false })`); every key is
  configurable (`setup({ keys = { ... } })`).
- [x] `<C-w>h/l` documented; `<Tab>`/`<S-Tab>` cycle panel, old, new.

## 2. Layout and look

- [x] Even columns, 30-column panel, re-applied on VimResized.
- [x] Scroll-bound, row-aligned sides: diff filler for hunks, plus matching blank rows for every
  comment thread (nvim's diff mode does not count virtual lines).
- [x] tuicr colours: added/removed backgrounds, stronger intra-line, `@@` hunk headers on both
  sides, line numbers, signs on commented lines.
- [x] Winbar per pane: side, path, `[i/N]`, reviewed, thread count, commit/MR/range label.
- [x] File panel: coloured status letter, reviewed ✓, thread count, current-file marker.
- [x] Panel without numbers/signs; the diff windows' options and `diffopt` are restored on close.

## 3. Review one commit at a time

- [x] Commit list in the panel for base..HEAD (`:Review`) and the MR's commits (`:ReviewMR`);
  `)`/`(` step, `<CR>` picks.
- [x] Decided: the new side of a commit is a detached git worktree at that commit (real files,
  LSP attaches; one worktree per repo, moved between commits so the server is reused).
  `git show` scratch buffers have no LSP; checking out in your own tree touches your work.
- [x] The whole range stays available ("all commits", and after the last commit); the winbar
  says which view is on screen.
- [x] Comments made on a commit carry tuicr's `commit_id` and show with that commit; `;t` lists
  all of them and jumps across views.
- [x] jj change ids in the list.

## 4. Replies and comment rendering

- [x] GitLab discussion ids kept.
- [x] `a` replies to the thread at the cursor; general threads from the panel (`<CR>`) or `;t`.
- [x] `x` resolves / reopens (PUT .../discussions/<id>).
- [x] Local replies: a comment at the same anchor, which is how agents reply too.
- [x] Threads drawn as blocks: author, relative time, badges, wrapped body, indented replies
  with a connector, user / agent / GitLab highlight groups.
- [x] `o` folds a thread (`O` all of them) (resolved ones start folded); `m`/`M` jump between threads.
- [x] Review-level threads in the panel and in `;t`.
- [x] Agent comments marked `ai-generated`.

## 5. Verification still owed

- [x] `:ReviewPublish` end to end on a throwaway MR (gitlab.com, Sean-Leishman/tuicr-review-test
  !1, 2026-12-07): unchanged / added / removed lines, a range, a file comment, a review note
  and a commit-view comment all landed with the right positions; one bulk publish, nothing
  posted twice, agent replies kept local, dirty-tree guard refused; reply and resolve worked.
  It found that commit-view drafts need `commit_id`, or GitLab moves them onto the MR head.
- [x] Publish guard for a dirty tree (smoke test); the HEAD-is-not-MR-head guard was checked
  with a stubbed API on 2026-12-06.
- [x] `:ReviewMR` on a colocated jj repo: `jj new <head>` lands on the MR head, and no
  `jj git import` is needed after the fetch (jj imports on every command).
- [x] `dd` with several comments opens a picker. tuicr 0.30 keeps the session file, reviewed
  marks included, when the last comment is deleted (the other copy's store drops it).
- [x] Large prompts: 2 MB goes through `tmux load-buffer`/`paste-buffer` whole; inside tmux
  the clipboard provider is tmux, so OSC52 is not involved. Over SSH without tmux, OSC52
  limits are the terminal's.
- [x] Headless smoke test: `test/smoke.sh`.

## 6. Housekeeping

- [x] tuicr 0.30 pinned in the README; `:Review` refuses other versions with a clear message.
- [x] README: the session model (by path, outside tuicr's store), `:ReviewSend`'s dependency
  on `tuicr-popup --deliver`, and `TUICR_UI=nvim` (it exists in this copy's dotfiles).
- [x] Sessions do not show in tuicr's own session list here (they are outside its store); a
  review started in nvim stays in nvim.
- [x] 2026-12-07, overriding the earlier "do not push" decision: pushed to
  github.com/Sean-Leishman/tuicr-review.nvim (private) so the other copy can take these changes.

## 7. Open (audit of 2026-12-12)

- [x] Publish at the lines comments now sit on (after follow_code), outdated ones as quoted notes.
- [x] Link published comments to their forge discussion by id, not by text (same text twice,
  several notes in one GitHub review body).
- [x] Deleting a thread's first comment: re-parent its replies, move anchors and resolved.
- [x] Comments in a `V+<CR>` range view: record the range base, use it for in_view and publish.
- [x] jj-only: the 2 s poll runs `jj log` on the main loop; only re-read @- when the op log moves.
- [x] A jj working copy nested in a git repo resolves to the git repo.
- [x] `;m` on a comment made on uncommitted work.
- [x] `;g`'s callees-first order is lost on the next live refresh.
- [x] The fallback cleanup does not restore a buffer's own earlier maps.
- [x] Popup mode: `:cq` sends nothing, every review opened is sent; a copy that never reached
  Claude says its comments now count as sent.
- [ ] `;S` sends no GitLab/GitHub threads; `;s` sends the one at the cursor. Decide whether `;S`
  should add the threads you replied to.
- [x] Tests: a fake `gh` (`test/github.sh`); `;g`, `:ReviewDiagram`, `o`/`O`, m/M, C, `;c`, `;t`,
  R, `;S`; publishing where code moved; the real tuicr-popup prompt when installed.
- [ ] A test of popup mode (`TUICR_UI=nvim tuicr-popup`, `:cq`, two reviews): needs tmux.
- [x] Each thread is for the agent (`c`) or the MR/PR (`gc`), shown in its header; `;a` switches.
- [x] UI audit of 2026-12-20: MR threads in commit views (following their code), `:Review` finds
  the MR of the checked-out head, `;S` asks which Claude pane (this repo's checkouts first),
  the panel counts what waits to be sent and published, `;l` picks a commit, `;t` reaches a
  thread made on a commit range, `m` reaches a new reply in another view.
- [ ] `C` and `;c` are always for the agent until `;a`; an unnamed `:Review` starts a new
  session once its base moves (the second round of commits), leaving the earlier threads.
- [ ] README: GitLab-only wording left (tagline, `R`, `<leader>cs`), "nothing makes jj snapshot".
