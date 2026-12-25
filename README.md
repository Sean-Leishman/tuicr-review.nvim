# tuicr-review.nvim

Code review in Neovim for agent-written diffs and GitLab merge requests.

- **Real buffers:** the new side of every diff is a real file, so treesitter, LSP,
  go-to-definition, references and hover all work while you review.
- **Or every file in one buffer** (`;f`), to scroll the whole change; `gd` there opens the real
  file at that spot, and `<C-o>` comes back.
- **tuicr's keys:** inside the review the diff windows are read-only and take tuicr's single
  keys (`c` comments, `}` next file, `m` next comment, ...). The file stays editable everywhere else.
- **Who a comment is for:** each thread of yours is for the agent (`c`) or for the MR/PR
  (`gc`), never both, and says so in its header: `[you → agent]` or `[you → GitLab]`;
  others' threads on the MR read `[@bob on GitLab]`. `;a` switches one.
- **Notes to Claude:** comments are stored in a [tuicr](https://github.com/agavra/tuicr)
  session. `tuicr-popup` turns them into a prompt, the agent replies with
  `tuicr review add`, and the replies appear in the thread within a second.
- **Notes to GitLab:** the same comments go to the MR as draft notes (the drafts gitlab.nvim
  and the web UI show) and are published as one review. Reply to and resolve GitLab threads in place.
- **Notes to GitHub:** the same on a PR, through your pending review, submitted as one review.
- **One commit at a time:** step through the commits of the range, each with LSP.
- **jj:** colocated or not. Revsets work (`master@origin`, `trunk()`, change ids), commits are
  listed by change id, and an MR is checked out with `jj new`. A working copy without a
  `.git` (a non-colocated repo, or a `jj workspace add` workspace) is reviewed through a
  shadow git dir in the cache: it borrows jj's objects, ignores `/.jj/`, and keeps its HEAD
  and index at `@-`, so the working copy is plain git (`status`, `diff HEAD`, new files) and
  nothing makes jj snapshot. Fetching an MR (then `jj git import`) and worktrees use jj's
  own store.

## Workflow

1. **Open.** `:Review` for what the agent just did, `:Review main` for a branch, `:ReviewMR`
   to pick an MR/PR from a list. A branch that is the head of an open MR/PR is found on its
   own: its threads load and `;P` knows where to go.
2. **Read.** `}` files, `]` hunks, `)` commits (or `;l` to pick one, `V`+`<CR>` in the panel
   for a range), `r` marks a file reviewed. The MR's threads show in every view, on the code
   they are about.
3. **Comment.** `c` for the agent, `gc` for the MR/PR; `;a` switches a thread. Its header says
   which: `[you → agent]`, `[you → GitLab]`.
4. **Send.** `;S` to Claude, `;P` to the MR/PR. The panel counts what is waiting for each
   (`2 for the agent`, `1 for GitLab`).
5. **Again.** Claude's replies and new code appear as they land: `m` to the next comment, `;v`
   for what changed since, `x` to resolve.

**Which Claude.** `;S` and `;s` paste into a tmux pane running `claude`, in any tmux session.
One pane in this repo is used as it is; otherwise you choose, the likeliest first: the one
you chose last, panes in this checkout, panes in another checkout of the same repo (a
`git worktree` or a `jj workspace`), then the rest, with this tmux session's ahead in each.
Backing out sends nothing and marks nothing sent. No tmux or no pane: the clipboard.

## Layout

```
 files                  │ old 77ac6a77:f.lua      │ new f.lua      [1/2] · 1 thread · all 2 commits
 Review main            │      4 local x4 = 4     │      4 local x4 = 4
                        │        @@ -5,1 +5,1 @@  │        @@ -5,1 +5,1 @@
 Commits 2  ( )         │      5 local x5 = 5     │  ▎   5 local x5 = 50
 ● all commits          │                         │          ┌─ you · just now
   dab703ae B: change x5│                         │          │ This changes the default; is 50 right?
   df28fecb C: add g    │                         │          │  ↳ Claude · just now · ai-generated
                        │                         │          │    Yes: it matches g.lua.
 Files 0/2 reviewed     │                         │          └─
 ▌M   f.lua 1           │      6 local x6 = 6     │      6 local x6 = 6
  A   g.lua             │        ╱╱╱╱╱╱╱╱╱╱╱╱╱╱╱╱ │     11 local y1 = 1
```

The diff opens **stacked**, like tuicr's unified view: one window holding the real file
(so LSP works), each hunk's removed lines shown above their place as code on red with their
old line numbers, added lines on green, and the changed part of a changed line stronger.
Unchanged code folds away. `;d` switches to side by side (old | new) and back, as tuicr's
`:diff` does; `setup({ layout = "side" })` makes that the default.

`;f` puts **every file in one buffer**, one under the other (`layout = "all"` opens that way),
and again opens the file at the cursor. Removed lines are lines of their own there, so `c` on
one comments on the old side; on a file's header it comments on the file. No server knows that
buffer, so the LSP keys (`gd` `gD` `gi` `grr` `gri` `grt` `go` `gs` `gl` `gO` `K` `<C-]>`) open the file itself on
the same line and are pressed there. You are back when they find nothing, when you close a popup
(references in Telescope, say) without picking, and after `K` `gs` `gl` when you move. It shows no diagnostics, and colours only languages with a
treesitter parser.

A bar next to the code
marks added (`▌` green) and removed (`▌` red) lines, after the number and any diagnostic
signs, as in tuicr; next to it, a thread's author initial in their colour marks the line it
hangs from, like GitLab's avatar.

Side by side, old and new scroll together and stay row-aligned: diff filler covers added and removed lines,
and every comment thread gets matching blank rows on the other side. Colours follow tuicr's
(green added, red removed, stronger for the changed characters), blended into your colorscheme.

## Keys

Inside the review's windows (buffer-local, gone when you leave them). `?` shows them.

| Key | | tuicr |
|---|---|---|
| `c` | New thread on the line, or the visual selection, **for the agent**: `;S` sends it, `;P` never publishes it. The side is the window you are in | `c` |
| `gc` | The same, **for the MR/PR**: `;P` publishes it, `;S` never sends it | |
| `;a` | Switch the thread at the cursor (or on the panel row) between the agent and the MR/PR, until it is published | |
| `C` | Comment on the file | `C` |
| `;c` | Comment on the whole review | `;c` |
| `<CR>` | The thread at the cursor, selected in the threads pane | |
| `a` | Reply to the thread at the cursor: yours, an agent's, or a GitLab one. Put the cursor on the code line the thread hangs under | |
| `i` | Edit your comment at the cursor; on GitLab too when it is there (published, draft, or a reply you posted) | `i` |
| `dd` | Delete your comment at the cursor (a picker when there are several) | `dd` |
| `x` | Resolve / reopen the thread at the cursor: on GitLab when it is there, else marked beside the session | |
| `;r` | React with an emoji to the GitLab thread at the cursor (again: take it back) | |
| `;+` | 👍 the merge request (again: take it back); the panel shows the MR's reactions | |
| `o` / `O` | Fold / unfold the thread here (no thread: the code fold) / every thread in the file; resolved and outdated threads start folded, unless the agent has answered since you last closed the review (then "new reply", and the panel counts them) | |
| `m` / `M` | Next / previous comment, on into the next file | `m` / `M` |
| `]` / `[` | Next / previous hunk, on into the next / previous file | `]` / `[` |
| `;d` | Stacked / side by side | `:diff` |
| `;f` | Every file in one buffer / the file at the cursor | |
| `}` / `{` | Next / previous file | `}` / `{` |
| `j` / `k` | At the last / first line of a file, go on to the next / previous file | |
| `)` / `(` | Next / previous commit; past the last comes the whole range | `)` / `(` |
| `;l` | Pick a commit from a list, with the threads made on each | |
| `V` + `<CR>` | In the panel's commit list: the selected commits as one diff (oldest's parent to newest) | |
| `;v` | Changes since an earlier version: an MR's pushed versions and every HEAD the review has seen (after Claude's next round, or a rebase) | |
| `;m` | The code as it was when the thread at the cursor was made, the thread on its own line (also in the threads pane) | |
| `r` | Toggle the file reviewed (stored in the tuicr session) | `r` |
| `;o` | Open the thread's images and links in the browser | |
| `;t` | Threads pane on the right: every thread (this file's first), the selected one in full below. Moving in the list follows the code; moving in the code selects the thread on that line. In it, `<CR>` goes to the thread, `a` `i` `dd` `x` `;r` `;o` `;m` act on the comment under the cursor or the selected thread, `m`/`M` step threads, `q` closes | |
| `;g` | Call graph pane on the right, in the threads pane's place: a tree from callers down to what they call, each changed function numbered in review order (callees first), with its threads and ✓ when the file is reviewed. The function at the cursor is highlighted; the file panel and `}` follow the order. In it, `<CR>` goes to a function, `y` copies the graph as mermaid, `q` closes | |
| `R` | Reload comments and GitLab threads | (`:e`) |
| `<Tab>` / `<S-Tab>` | Next / previous pane: panel, old, new | `<Tab>` |
| `;S` | Send unsent comments to Claude: each with the code it was made on and the thread before it. Several Claude panes: asks which | |
| `;s` | Send just the thread at the cursor; a GitLab or GitHub thread goes as context (where, code, every note) | |
| `;P` | Publish your comments to the GitLab MR or GitHub PR | (`:submit`) |
| `q` | Close the review | (`:q`) |
| `?` | Help: keys by section and the main commands (also `:ReviewHelp`) | `?` |

`<C-w>h` / `<C-w>l` move between panes too. Vim motions, search and every LSP key (`gd`,
`grr`, `K`, ...) work as usual; `]` and `[` are taken whole, so `]d`-style maps are not
available inside the review windows. Keys that would edit are blocked
in the review windows, rename and code actions (`grn`, `gra`, `<F2>`-`<F4>`) included; open the file in another tab to change it. In the panel, `<CR>` opens
the file, commit or general thread under the cursor.

Outside a review, these global maps open one or act on the open one:

| Key | Command | |
|---|---|---|
| `<leader>co` | `:Review [rev]` | Review the working tree against HEAD (or HEAD~1 when clean), or against the merge base with `rev` |
| `<leader>cm` | `:ReviewMR [iid]` | Review a GitLab MR or GitHub PR against its own base; without `iid` a picker (Telescope with a preview when installed; `<C-s>` cycles all open / waiting for your review / opened by you); also `:Review !iid` (`#iid` too) |
| `<leader>cc` `cf` `cg` `cd` | `:ReviewComment` `:ReviewFile` `:ReviewNote` `:ReviewDelete` | Comment on line / file / review, delete |
| `<leader>cs` `cP` | `:ReviewSend` `:ReviewPublish` | Send to Claude, publish to GitLab |
| `<leader>cn` `cp` `cq` | | Next / previous file, close |
| | `:ReviewThreads` `:ReviewRefresh` `:ReviewHelp` | |
| | `:ReviewGraph` | The `;g` graph |
| | `:ReviewDiagram [file]` | Draw the ```` ```mermaid ```` block at the cursor (in Claude's reply, a note, any buffer), or a `.mmd` file, as text on the right |
| | `:ReviewClose` | Close the review. Always gets you out, even when the review is broken (see below) |

The comment box submits with `:w` or `<C-s>`; `q` cancels.

## Setup

```lua
{
  "Sean-Leishman/tuicr-review.nvim",
  lazy = false, -- `nvim +Review` from tuicr-popup needs the commands at startup
  config = function()
    require("tuicr_review").setup({
      layout = "side",            -- or "all"; "stacked" is the default
      keys = { resolve = "X" },   -- change a review key; false turns one off
      leader = { send = false },  -- change or drop a global map; `leader = false` drops them all
    })
  end,
}
```

Key names are the ones in `require("tuicr_review").config`.

## Requirements

- Neovim 0.10+ (0.12 for character-level highlights inside changed lines), git, `jq`
- [tuicr](https://crates.io/crates/tuicr) **0.30** (`cargo install tuicr --version 0.30.0`): its
  session format and CLI store the comments. Session paths work from 0.28; 0.30 is the tested
  release, and `:Review` refuses any other version with a message saying so (raise
  `supported` in `session.lua` after running `test/smoke.sh` against a new one).
- For Claude delivery: `tuicr-popup` from [dotfiles](https://github.com/Sean-Leishman/dotfiles)
  (`bin/.local/scripts`). `:ReviewSend` runs `tuicr-popup --deliver <session>` (`;s` adds `--only <id>`, which needs the
  tuicr-popup of December 2026), which builds the
  prompt, so without it sending does nothing. `TUICR_UI=nvim tuicr-popup [base|!iid]` opens this
  review in a tmux window and sends the comments when nvim exits; the `/tuicr` Claude Code mod uses it.
- For GitLab: [`glab`](https://gitlab.com/gitlab-org/cli), authenticated (`glab auth login`)
- For GitHub: [`gh`](https://cli.github.com), authenticated (`gh auth login`). A repo whose
  `origin` is on github.com is reviewed against GitHub, any other against GitLab.
- Optional: jj (colocated repos), tmux
- For `:ReviewDiagram`: [mermaid-ascii](https://github.com/AlexanderGrooff/mermaid-ascii)
  (without it you get the mermaid source). `;g` needs a treesitter parser for the language
  (changes elsewhere show as "top level"). Edges come from the LSP server: its call hierarchy
  (clangd, pyright, rust-analyzer, gopls), else go-to-definition on each call site
  (lua-language-server). With no server, a call counts only when it names a changed function
  in the same file.

## How it works

- **Sessions:** one per repo and base commit, under `stdpath("data")/review/sessions/`. They
  are tuicr session files (format 1.3) the plugin writes itself (tuicr has no command that
  creates one) and always addresses by path, so `tuicr review add/comments --session <path>`
  works on them. They live outside tuicr's own store, so the tuicr TUI's session list does not
  show them: a review started in nvim stays in nvim. Reviewed marks are the session's own
  `reviewed` field; deleting the last comment keeps the file.
- **Commits:** the range's commits come from `git log base..HEAD` (with jj change ids). Picking
  one shows exactly its diff. Its new side is a checkout you already have at that commit
  with no changes (your own, usually for the last commit, or any `git worktree`), else a
  detached `git worktree` of the plugin's under `stdpath("cache")/review/worktrees/`: real
  files either way, so LSP attaches. The range view always uses your checkout. A plain
  `git show` buffer would be instant but has no LSP, and checking the commit out in your own
  tree would touch your work. There is one worktree per repo, moved from commit to commit, so
  the language server starts once (a large project pays one extra index). Closing the review
  removes it.
- **Comments on a commit** are stored with tuicr's `commit_id` and drawn only with that commit.
  Comments on the whole range, and the MR's threads, also show in a commit's view when that
  commit has the code they are about. `;t` lists both and jumps between views. They go to
  GitLab against that commit's diff.
- **Comment text:** markdown, as far as review comments use it. Fenced code blocks are
  highlighted with treesitter (an untagged block or a GitLab ```` ```suggestion ```` takes the
  file's language) and never wrapped; `code`, **bold**, *italic*, links, lists and quotes are
  styled. Images cannot be drawn inside virtual lines (nor in a terminal without an image
  protocol), so they show as `🖼 alt` and `;o` opens them. You show as `@username (you)` once
  your GitLab username is known (MR reviews), agents by name, and every other author in a
  colour of their own: tuicr's palette and hash, so a person has the same colour in both.
  Threads are drawn as tuicr draws them, a box in the colour of whoever started it with a
  `[@author] L12` badge per note. Every chooser (which comment, emoji, link) uses
  Telescope when it is installed.
- **Speed:** GitLab threads, drafts and reactions load in the background, in parallel, after
  the diff is on screen; the MR head is fetched while its details load; the project is
  addressed by its path, not glab's `:id` (a lookup per call).
- **Live:** the review follows the code. Every two seconds it checks `git status` and HEAD in
  the background; when Claude or you change files, commit or rebase, the buffers reload and
  the file list and diff update where you are. A review opened by name (`:Review main`, an MR)
  keeps its session when a rebase moves its base.
- **Comments follow the code,** as GitLab's do: a comment keeps the lines it was made on and
  the commit, so when code moves it moves with it, and when its lines are changed or gone
  the thread is marked `outdated made on <commit>` and folded. `;m` shows it on the code it
  was made on (from a worktree at that commit; jj keeps rewritten commits, so this works
  after `jj` edits too). GitLab and GitHub threads follow their code the same way from the
  position the forge gives (GitHub's outdated ones stay where they were, marked).
- **Versions:** `;v` shows what changed since an earlier version, limited to this review's
  files (so a rebase brings in only main's changes to them). `(` returns to the commits.
- **Threads:** every `c` starts a thread, so a line can carry several. `a` replies inside the
  thread at the cursor (a picker when the line has more than one); tuicr's comments have no
  parent, so which thread a reply belongs to is kept beside the session in
  `<session>.threads.json` (with the local threads you resolved). Agents reply with `tuicr review add` at the same spot, so an
  agent's comment joins the latest thread there. Agent comments are marked `ai-generated`.
  Once your comment is on GitLab, its discussion's replies appear in your thread, `a` answers
  in that discussion and `x` resolves it. Replies you write before publishing go up with the
  comment as one note.
- **MR checkout:** fetches `refs/merge-requests/N/head` (so MRs from forks work) and the target
  branch. Git switches to a local branch named like the source branch, never moving an
  existing one. jj runs `jj new <head>`; jj imports the fetched refs itself.
- **Positions:** built like gitlab.nvim's: added lines get `new_line`, removed lines
  `old_line`, unchanged lines both; ranges get a `line_range` with `sha1(path)_old_new` line
  codes. A line GitLab refuses is posted as a note quoting `file:line`.
- **Getting out:** `:ReviewClose` (and `q`) runs every step of closing guarded, then sweeps
  up by markers the review leaves on its tab and on the buffers it made read-only: so it
  restores the files, keys and layout even after an error, windows closed by hand, or the
  plugin reloaded. An error inside the review is reported once, naming `:ReviewClose`.
- **Safety:** publishing refuses when the checkout is not the MR head or has uncommitted
  changes. Agent replies are never posted, and nothing is posted twice
  (`<session>.gitlab.json` records what went up). Replies and resolving act on GitLab at once;
  new comments go through drafts.

## Testing

`test/smoke.sh` builds a scratch repo with two commits and drives a review headlessly;
`test/jj.sh` does the jj cases (colocated, non-colocated, and a workspace: commits,
uncommitted work, one commit, live refresh, an MR). tuicr
stores the comments and `test/fake-glab` stands in for GitLab. It covers comments, agent
replies, alignment, reviewed marks, deletion, the commit view, replies, resolve and publish,
who each comment is for, and most keys. When tuicr-popup is installed (`TUICR_POPUP`, else
`~/.local/scripts/tuicr-popup`) it also checks the prompt Claude gets. `test/github.sh` does
the same for a GitHub PR with `test/fake-gh`. Run them after upgrading tuicr or Neovim.

## Limitations

- GitHub: drafts are your pending review, and publishing submits it as one review (a comment,
  not an approval). GitHub takes lines only inside the PR diff's hunks; anything else (a line
  outside them, a comment made on one commit, a review note) goes into the review's body,
  quoting where it was. That body is kept in nvim until you publish, since GitHub will not
  edit a pending review's body. Conversation-tab comments have no threads: `a` on one posts a
  new one. Only the first 100 threads (50 comments each) load.

- Comments made before comments kept their lines (December 2026) stay on their line number.
- In the range view the new side is the working tree; a range that does not end at your
  checkout cannot be reviewed that way (its commits can, one at a time).
- `;g` blocks while it asks the LSP server: once or twice per changed function, or once per
  matching call site without call hierarchy (up to 3 s each, plus up to 3 s for servers to
  attach). Only calls between changed functions are drawn, not
  their unchanged callers.
- Opening an MR and publishing still wait for GitLab (about a second); only the first 100
  discussions and MRs load.
