# tuicr-review.nvim

Code review in Neovim for agent-written diffs and GitLab merge requests.

- **Real buffers:** the new side of every diff is the checked-out file, so treesitter, LSP,
  go-to-definition, references and hover all work while you review.
- **Notes to Claude:** comments are stored in a [tuicr](https://github.com/agavra/tuicr)
  session. `tuicr-popup` turns them into a prompt, the agent replies with
  `tuicr review add`, and the replies appear under your comments within a second.
- **Notes to GitLab:** the same comments go to the MR as draft notes (the drafts gitlab.nvim
  and the web UI show) and are published as one review.
- **jj:** revsets work in colocated repos (`master@origin`, `trunk()`, change ids), and an MR
  is checked out with `jj new`.

## Layout

```
 files          │ old (base, read-only)     │ new (working tree: LSP)
 > M lua/a.lua [2] │  ...                      │  ...
   A lua/b.lua     │                           │  ▎ you (draft): why?
                   │                           │  ▎ Claude: fixed in 3f2a
```

## Commands and keys

| Key | Command | |
|---|---|---|
| `<leader>co` | `:Review [rev]` | Review the working tree against HEAD (or HEAD~1 when clean), or against the merge base with `rev` |
| `<leader>cm` | `:ReviewMR [iid]` | Pick or check out a GitLab MR and review it against its own base; also `:Review !iid` |
| `<leader>cc` | `:ReviewComment` | Comment on the line, or a visual range. The side is the window you are in |
| `<leader>cf` | `:ReviewFile` | Comment on the whole file |
| `<leader>cg` | `:ReviewNote` | Comment on the whole review |
| `<leader>cd` | `:ReviewDelete` | Delete one of your comments on this line |
| `<leader>cs` | `:ReviewSend` | Send unsent comments to Claude (paste into its tmux pane, or copy) |
| `<leader>cP` | `:ReviewPublish` | Post unposted comments to the MR as drafts and publish them as one review |
| `<leader>cn` / `cp` | | Next / previous file |
| `<leader>cq` | `:ReviewClose` | Close the review |

In the file panel: `<CR>` opens a file, `R` reloads comments and MR threads, `q` closes.
The comment box submits with `:w` or `<C-s>`; `q` cancels.

## Requirements

- Neovim 0.10+, git, `jq`
- [tuicr](https://crates.io/crates/tuicr) (`cargo install tuicr`): its session format and CLI store the comments
- For Claude delivery: `tuicr-popup` from [dotfiles](https://github.com/Sean-Leishman/dotfiles)
  (`bin/.local/scripts`). `TUICR_UI=nvim tuicr-popup [base|!iid]` opens this review in a tmux
  window and sends the comments when nvim exits; the `/tuicr` Claude Code mod uses it.
- For GitLab: [`glab`](https://gitlab.com/gitlab-org/cli), authenticated (`glab auth login`)
- Optional: jj (colocated repos), tmux

## Install (lazy.nvim)

```lua
{
  "Sean-Leishman/tuicr-review.nvim",
  lazy = false, -- `nvim +Review` from tuicr-popup needs the commands at startup
  config = function()
    require("tuicr_review").setup()
  end,
}
```

## How it works

- **Sessions:** one per repo and base commit, under `stdpath("data")/review/sessions/`. They
  are tuicr session files (format 1.3) addressed by path, so `tuicr review add/comments
  --session <path>` works on them. The tuicr TUI does not list them.
- **MR checkout:** fetches `refs/merge-requests/N/head` (so MRs from forks work) and the target
  branch. Git switches to a local branch named like the source branch, never moving an
  existing one; jj runs `jj new <head>`.
- **Positions:** built like gitlab.nvim's: added lines get `new_line`, removed lines
  `old_line`, unchanged lines both; ranges get a `line_range` with `sha1(path)_old_new` line
  codes. A line GitLab refuses is posted as a note quoting `file:line`.
- **Safety:** publishing refuses when the checkout is not the MR head or has uncommitted
  changes. Agent replies are never posted, and nothing is posted twice
  (`<session>.gitlab.json` records what went up).

## Limitations

- Comments are anchored by line number and do not move when you edit the file afterwards.
- The new side is always the working tree; a range that does not end at your checkout cannot
  be reviewed.
- GitLab calls are synchronous (a short pause when opening an MR or publishing), and only
  the first 100 discussions load.
