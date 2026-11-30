# mimir-helper

This repo contains useful command shortcuts to increase your productivity.

- Mimir-related commands start with `mimir`. Use `mimir -h` to see all available commands.
- Ram consumption-related commands start with `node-eat`. Use `node-eat -h` to see all available commands.
- Works in zsh and bash (including macOS's bash 3.2).

## Worktree workflow

The aliases expect Mimir as a bare clone with one git worktree per branch:

```
~/mimir-stuff/mimir/.git        bare repository
~/mimir-stuff/mimir/develop     main worktree, holds your local config (.env, Kelda config, ...)
~/mimir-stuff/mimir/<branch>    one folder per branch you work on
```

Set `MIMIR_REPO` and `MIMIR_MAIN_WORKTREE` at the top of `.bash_aliases` if yours differ. To convert a normal clone:

```sh
git clone --bare git@github.com:Mjoll/mimir.git ~/mimir-stuff/mimir/.git
git -C ~/mimir-stuff/mimir config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C ~/mimir-stuff/mimir fetch origin
git -C ~/mimir-stuff/mimir worktree add develop develop
```

Every `mimir` command runs in the worktree you are currently inside (from any subfolder). Outside a worktree it uses the main one, and `mimir -w <worktree> <command>` targets a specific one from anywhere. `mimir -wh` shows which worktree will be used.

```sh
mimir -wn '#21978/fix-thing'   # create worktree 21978-fix-thing (existing local/remote branch, or new from develop)
mimir -i                       # install dependencies in it
mimir -r                       # run the app from this worktree
mimir -wg develop              # jump to another worktree
mimir -wl                      # list worktrees
mimir --wt-rm 21978-fix-thing  # remove a clean worktree; the branch is kept
```

### Shared local config via symlinks

Gitignored local files are set up once in the main worktree and symlinked into every other worktree, so you configure the stage and Kelda only once. `mimir -wn` links them automatically; run `mimir -wln` in an existing worktree to (re)link. The shared paths are every `.env*` file at the repo root plus `MIMIR_SHARED_PATHS` (`private.yml`, `CLAUDE.local.md`, `.claude/settings.local.json`, `clients/kelda/.kelda`, `clients/kelda/.minio`). Existing real files are never overwritten.

Since the files are shared, `mimir -c` in any worktree rewrites the one `.env` for all of them. It records the worktree it ran in (`LOCAL_WS_DIR`); that's harmless because only one local stack can run at a time, as they use the same ports. Run `mimir -c` again if your IP changes.

### Environment variables

- `LOCALIP` is detected once per terminal; `mimir -s-lip` re-detects it after a network change.
- `MIMIR_GIT_ROOT_DIR` (needed by `kelda run --dev`, `avidHelper` and Kelda e2e tools) follows you: it is updated whenever you `cd` into a worktree, and every `mimir` command sets it to the worktree it runs in.

### Kelda

`mimir -bk` builds the Kelda packages and the `kelda:dev` docker image from the current worktree; `mimir -sv-k` / `mimir -dbg-k` run that image. The docker image tag is shared, so the last worktree you built from is the one that runs.

Tools installed with `npm link` (`mimir -bm`, `-bls`, `-bk-t`) point at the worktree you built them in; rebuild from another worktree to switch.

## How to Use:

### MAC

1. **Set up your custom aliases file (e.g., `.my_aliases`):**
   - Copy `.bash_aliases` from this repo to your home directory (e.g. as `~/.my_aliases`).
   - Update `MIMIR_REPO` / `MIMIR_MAIN_WORKTREE` at the top if your layout differs.

2. **Source your aliases file in `.zshrc`:**
   - Add the following line to your `~/.zshrc` file if it’s not already present:
     ```sh
     [ -f "$HOME/.my_aliases" ] && source "$HOME/.my_aliases"
     ```
   - Replace `.my_aliases` with your chosen filename if different.

3. **Reload your terminal:**
   - Either restart your terminal or run:
     ```sh
     source ~/.zshrc
     ```

**Note:** Terminal sessions that were already open need to be restarted, or run the `source` command above in each of them.

### Linux / WSL setup

1. **Modify `MIMIR_REPO` in `.bash_aliases` file** to point to your bare clone folder.

2. **Copy the `.bash_aliases` file to your user root where `.bashrc` is located.**

3. **Reload your terminal:**
   - Either restart your terminal or run:
     ```sh
     source ~/.bashrc
     ```

**Note:** Terminal sessions that were already open need to be restarted, or run the `source` command above in each of them.
