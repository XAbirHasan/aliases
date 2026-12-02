# ============================================================
# Mimir configuration
# ============================================================
# Works in bash (3.2+) and zsh.
#
# Expected layout: a bare clone with one git worktree per branch next to it.
#
#   $MIMIR_REPO/.git        bare repository
#   $MIMIR_REPO/develop     worktree (the "main" one, holds the shared local config)
#   $MIMIR_REPO/<branch>    any other worktree
#
# Every `mimir` command runs against the worktree you are currently inside.
# Outside any worktree it falls back to $MIMIR_MAIN_WORKTREE, and
# `mimir -w <name> <command>` targets a specific worktree from anywhere.

MIMIR_REPO="$HOME/mimir-stuff/mimir"
KELDA_DIR="$HOME/mimir-stuff/kelda"
MIMIR_MAIN_WORKTREE="develop"
MIMIR_BASE_BRANCH="develop"

# Untracked, gitignored local files that every worktree shares through a symlink
# to the copy in the main worktree. `.env*` files at the repo root are always
# included. Run `mimir -c` once in the main worktree to create `.env`.
MIMIR_SHARED_PATHS=(
  "private.yml"
  "CLAUDE.local.md"
  ".claude/settings.local.json"
  "clients/kelda/.kelda"
  "clients/kelda/.minio"
)

# ---------------- internal helpers (not meant to be called directly) ----------------

_mimir_log() {
  echo "[mimir] $*"
}

_mimir_main_path() {
  echo "$MIMIR_REPO/$MIMIR_MAIN_WORKTREE"
}

# Absolute path of an existing directory with symlinks and '..' resolved, so
# that 'develop', './develop' and 'develop/' all compare equal.
_mimir_canon() {
  (cd "$1" 2>/dev/null && pwd -P)
}

# Prints the top level of the mimir worktree containing $1 (default: $PWD),
# or fails when $1 is not inside a worktree of $MIMIR_REPO.
_mimir_worktree_of() {
  local dir repo common top
  dir=$(_mimir_canon "${1:-$PWD}") || return 1
  repo=$(_mimir_canon "$MIMIR_REPO") || return 1
  # Only folders under $MIMIR_REPO are handed to git; this runs on every cd and
  # must not execute git inside unrelated, possibly untrusted, repositories.
  case "$dir/" in
    "$repo"/?*) ;;
    *) return 1 ;;
  esac
  common=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "$(_mimir_canon "$common")" = "$repo/.git" ] || return 1
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  echo "$top"
}

# Prints the root of the worktree named $1 (folder name or branch name). Fails
# unless that folder is itself the root of a worktree of $MIMIR_REPO, which
# rejects names such as '../elsewhere' or 'develop/server'.
_mimir_find_worktree() {
  local name="$1" candidate top
  [ -n "$name" ] || return 1
  for candidate in "$MIMIR_REPO/$name" "$MIMIR_REPO/$(_mimir_dir_for_branch "$name")"; do
    [ -d "$candidate" ] || continue
    top=$(_mimir_worktree_of "$candidate") || continue
    if [ "$top" = "$(_mimir_canon "$candidate")" ]; then
      echo "$top"
      return 0
    fi
  done
  return 1
}

# The worktree a command operates on: $MIMIR_TARGET_WORKTREE (set by -w), the
# worktree containing $PWD, or the main worktree.
_mimir_root() {
  if [ -n "$MIMIR_TARGET_WORKTREE" ]; then
    _mimir_find_worktree "$MIMIR_TARGET_WORKTREE" && return 0
    _mimir_log "No worktree named '$MIMIR_TARGET_WORKTREE' in $MIMIR_REPO (see 'mimir -wl')" >&2
    return 1
  fi
  _mimir_worktree_of "$PWD" && return 0
  local main
  main=$(_mimir_main_path)
  if [ -d "$main" ]; then
    echo "$main"
    return 0
  fi
  _mimir_log "Not inside a mimir worktree and main worktree not found: $main" >&2
  _mimir_log "Update MIMIR_REPO / MIMIR_MAIN_WORKTREE at the top of this file." >&2
  return 1
}

# Branch names such as '#123/fix-thing' become directory names such as '123-fix-thing'.
_mimir_dir_for_branch() {
  echo "$1" | tr '/' '-' | tr -d '#'
}

# The pnpm store is shared by every worktree (and on Linux ~/.local/share/pnpm
# also holds pnpm itself), so only unreferenced packages are pruned.
_mimir_clean_pnpm_cache() {
  echo "Cleaning pnpm cache..."
  rm -rf .build "$HOME/.cache/pnpm"
  pnpm store prune
}

_clean_directories() {
  local dir_name="$1"
  echo "Removing all '$dir_name' directories..."
  find . -type d -name "$dir_name" -prune -exec rm -rf '{}' +
}

# Detects this machine's LAN IP (used by mimir's local dev servers so other
# devices/containers on the network can reach them).
_mimir_detect_local_ip() {
  if [[ "$OSTYPE" == "linux-gnu"* ]]; then
    hostname -I | awk '{print $1}'
  elif [[ "$OSTYPE" == "darwin"* ]]; then
    local iface ip
    # The default-route interface is the LAN one; scanning all interfaces in
    # order can pick a bridge or VPN address that Docker containers can't reach.
    iface=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
    case "$iface" in
      en*) ip=$(ipconfig getifaddr "$iface" 2>/dev/null) ;;
    esac
    [ -n "$ip" ] || ip=$(ipconfig getifaddr en0 2>/dev/null)
    echo "$ip"
  fi
}

_mimir_set_local_ip() {
  local ip
  ip=$(_mimir_detect_local_ip)
  if [ -z "$ip" ]; then
    _mimir_log "Could not detect a local IP (are you connected to a network?)"
    return 1
  fi
  export LOCALIP="$ip"
  echo "LOCALIP=$LOCALIP"
}

# Kelda's dev tools (kelda run --dev, avidHelper, e2e) read MIMIR_GIT_ROOT_DIR to
# find the source tree, so it must follow the worktree you work in.
_mimir_set_git_root() {
  local root
  root=$(_mimir_root) || return 1
  export MIMIR_GIT_ROOT_DIR="$root"
  [ "$1" = "--quiet" ] || echo "MIMIR_GIT_ROOT_DIR=$MIMIR_GIT_ROOT_DIR"
}

# Runs on every directory change: entering a mimir worktree points
# MIMIR_GIT_ROOT_DIR at it; leaving all worktrees keeps the last value.
# In bash this runs from PROMPT_COMMAND, so it preserves $? for prompts that show it.
_mimir_chpwd_hook() {
  local ret=$? root
  if [ "$PWD" != "${_MIMIR_LAST_PWD-}" ]; then
    _MIMIR_LAST_PWD="$PWD"
    if root=$(_mimir_worktree_of "$PWD"); then
      export MIMIR_GIT_ROOT_DIR="$root"
    fi
  fi
  return $ret
}

# Symlinks one shared path from the main worktree into worktree $1.
# Never overwrites a real file or directory already present in the worktree.
_mimir_link_one() {
  local root="$1" rel="$2" main src dst
  main=$(_mimir_main_path)
  src="$main/$rel"
  dst="$root/$rel"
  [ -e "$src" ] || return 0
  if [ -L "$dst" ]; then
    if [ "$(readlink "$dst")" = "$src" ]; then
      echo "  ok      $rel"
    else
      echo "  skip    $rel (symlink points elsewhere: $(readlink "$dst"))"
    fi
    return 0
  fi
  if [ -e "$dst" ]; then
    echo "  skip    $rel (a real file/dir exists; move it away to share the main one)"
    return 0
  fi
  # Older branches may lack an ignore rule; an unignored link could get committed.
  if ! git -C "$root" check-ignore -q -- "$rel"; then
    echo "  skip    $rel (not gitignored on this branch)"
    return 0
  fi
  mkdir -p "$(dirname "$dst")"
  ln -s "$src" "$dst" && echo "  linked  $rel"
}

_mimir_link_shared() {
  local root="$1" main rel
  main=$(_mimir_main_path)
  if [ "$(_mimir_canon "$root")" = "$(_mimir_canon "$main")" ]; then
    _mimir_log "This is the main worktree; it holds the originals, nothing to link."
    return 0
  fi
  _mimir_log "Linking shared local config from $main"
  for rel in $(cd "$main" && find . -maxdepth 1 -name '.env*' | sed 's|^\./||'); do
    _mimir_link_one "$root" "$rel"
  done
  for rel in "${MIMIR_SHARED_PATHS[@]}"; do
    _mimir_link_one "$root" "$rel"
  done
  if [ ! -e "$main/.env" ]; then
    _mimir_log "No .env in the main worktree yet: run 'mimir -c' there, then 'mimir -wln' here."
  fi
}

_mimir_worktree_new() {
  local branch="$1" base="${2:-$MIMIR_BASE_BRANCH}" dir wt_path
  if [ -z "$branch" ]; then
    echo "Usage: mimir --wt-new <branch> [base-branch (default: $MIMIR_BASE_BRANCH)]"
    return 1
  fi
  dir=$(_mimir_dir_for_branch "$branch")
  wt_path="$MIMIR_REPO/$dir"
  if [ -e "$wt_path" ]; then
    _mimir_log "$wt_path already exists"
    return 1
  fi

  # Fetch only the refs we need (the branch, if it exists on origin, plus the base)
  # instead of every remote branch.
  local refspecs=("+refs/heads/$base:refs/remotes/origin/$base")
  if git -C "$MIMIR_REPO" ls-remote --exit-code --heads origin "refs/heads/$branch" >/dev/null 2>&1; then
    refspecs+=("+refs/heads/$branch:refs/remotes/origin/$branch")
    _mimir_log "Fetching origin/$branch and origin/$base..."
  else
    _mimir_log "Fetching origin/$base..."
  fi
  git -C "$MIMIR_REPO" fetch origin "${refspecs[@]}" || return 1

  if git -C "$MIMIR_REPO" show-ref --verify --quiet "refs/heads/$branch"; then
    _mimir_log "Checking out existing local branch '$branch'"
    git -C "$MIMIR_REPO" worktree add "$wt_path" "$branch" || return 1
  elif git -C "$MIMIR_REPO" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    _mimir_log "Checking out remote branch 'origin/$branch'"
    git -C "$MIMIR_REPO" worktree add --track -b "$branch" "$wt_path" "origin/$branch" || return 1
  else
    _mimir_log "Creating new branch '$branch' from 'origin/$base'"
    git -C "$MIMIR_REPO" worktree add --no-track -b "$branch" "$wt_path" "origin/$base" || return 1
  fi

  # Local branches copied by the bare clone have no upstream and may be stale.
  if git -C "$MIMIR_REPO" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    git -C "$wt_path" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1 ||
      git -C "$wt_path" branch -q --set-upstream-to="origin/$branch"
    local behind
    behind=$(git -C "$wt_path" rev-list --count "HEAD..origin/$branch")
    if [ "$behind" -gt 0 ]; then
      _mimir_log "Warning: '$branch' is $behind commit(s) behind origin/$branch; run 'git pull --ff-only'."
    fi
  fi

  _mimir_link_shared "$wt_path"
  cd "$wt_path" || return 1
  _mimir_chpwd_hook
  git status -sb | head -n1
  _mimir_log "Next: 'mimir -i' to install dependencies (the pnpm store is shared, so this is quick)."
}

_mimir_worktree_go() {
  local name="$1"
  if [ -z "$name" ]; then
    git -C "$MIMIR_REPO" worktree list
    return 0
  fi
  local wt_path
  if ! wt_path=$(_mimir_find_worktree "$name"); then
    _mimir_log "No worktree '$name'. Existing ones:"
    git -C "$MIMIR_REPO" worktree list
    return 1
  fi
  cd "$wt_path" && _mimir_chpwd_hook
}

_mimir_worktree_remove() {
  local name="$1" wt_path
  if [ -z "$name" ]; then
    echo "Usage: mimir --wt-rm <worktree-name>"
    return 1
  fi
  if ! wt_path=$(_mimir_find_worktree "$name"); then
    _mimir_log "No worktree '$name' (see 'mimir -wl')"
    return 1
  fi
  # git deletes gitignored files without asking, which for the main worktree means the shared .env and Kelda config.
  if [ "$wt_path" = "$(_mimir_canon "$(_mimir_main_path)")" ]; then
    _mimir_log "Refusing to remove the main worktree ($MIMIR_MAIN_WORKTREE): the others link to its config."
    return 1
  fi
  # Leave the worktree first if we're inside it, so the shell isn't left in a deleted directory.
  local back="$PWD"
  case "$(_mimir_canon "$PWD")/" in
    "$wt_path"/*) cd "$MIMIR_REPO" ;;
  esac
  # git refuses when there are uncommitted or untracked changes; the branch itself is kept.
  if git -C "$MIMIR_REPO" worktree remove "$wt_path"; then
    _mimir_log "Removed $wt_path (branch kept)"
  else
    cd "$back"
    return 1
  fi
}

_mimir_help() {
  echo "Usage: mimir [-w <worktree>] [options]"
  echo
  echo "Commands run in the mimir worktree you are inside; outside one they use"
  echo "'$MIMIR_MAIN_WORKTREE'. Use '-w <worktree>' first to target another worktree."
  echo "Options taking a value accept both 'mimir --flag value' and 'mimir --flag=value'."
  echo
  echo "Options:"
  echo "--------------------------worktrees--------------------------"
  echo "  --wt-list, -wl                 List worktrees"
  echo "  --wt-new, -wn <branch> [base]  Create a worktree for <branch> (existing local, origin, or new from"
  echo "                                 [base], default '$MIMIR_BASE_BRANCH'), symlink shared config, cd into it"
  echo "  --wt-go, -wg <name>            cd into a worktree (by folder or branch name)"
  echo "  --wt-link, -wln                (Re)create shared-config symlinks in the current worktree"
  echo "  --wt-rm <name>                 Remove a clean worktree (the branch is kept)"
  echo "  --wt-prune                     Forget worktrees whose folders were deleted by hand"
  echo "  --where, -wh                   Show which worktree mimir commands will use"
  echo
  echo "--------------------------mimir development--------------------------"
  echo "  --go, --find, -f               Go to the worktree root"
  echo "  --go-kelda, --find-kelda, -fk  Go to the kelda dir (~/mimir-stuff/kelda)"
  echo "  --open, --code, -o             Open the worktree in Visual Studio Code"
  echo "  --config, -c, --setting, -s    Configure mimir stacks and sub-system (writes the shared .env)"
  echo "  --run, -r [serve2 args]        Run mimir app (Vue 3), e.g. 'mimir -r --no-schedule'"
  echo "  --run2, -r2 [serve2 args]      Run mimir app in Vue 2 mode without scheduled background tasks"
  echo "  --hook, -hk                    Run mimir clientHookTestServer"
  echo "  --lint, -lt                    Run mimir lint (oxlint)"
  echo "  --validate, -vld               Run mimir validate (faster, less noisy incremental check)"
  echo "  --check, -ck <subsystemName>"
  echo "                                 Run mimir check (if 'subsystemName' is provided then only run check for that)"
  echo "  --test, -t                     Run mimir test"
  echo "  --quick-test, -qt              Run mimir quick-test (skips slower fixtures)"
  echo "  --container-start, -cs         Start the docker containers used by tests"
  echo "  --container-stop, -cx          Stop the docker containers used by tests"
  echo "  --branch-check, -bc            Check your branch is up to date / mergeable"
  echo "  --build, -bld                  Build mimir (kelda + mtools)"
  echo "  --deploy-function, -df <functionName>"
  echo "                                 Deploy a specific lambda function (required)."
  echo "                                 Run this from inside the target service directory (e.g. server/core)"
  echo "  --build-doc, -bd               Build api doc locally"
  echo "  --install, -i, --install2, -i2 Install all dependencies (bootstraps pnpm if needed)"
  echo "  --build-mtools, -bm            Build mtools and 'npm link' it (global bins point at this worktree)"
  echo "  --build-localstage, -bls       Build the 'stage' tool and 'npm link' it (points at this worktree)"
  echo "  --eslint-diff, --lint-diff <branch> <max-old-space>"
  echo "                                 Run eslint only diff changes (.ts, .vue files)"
  echo "                                  'branch' default to '$MIMIR_BASE_BRANCH'"
  echo "                                  'max-old-space' default to '5120'MB (5GB)"
  echo ""
  echo "--------------------------kelda dev tools--------------------------"
  echo "  --build-kelda , -bk            Build kelda packages and the 'kelda:dev' docker image from this worktree"
  echo "  --build-kelda-tool , -bk-t     Build kelda developer tool and 'npm link' it (points at this worktree)"
  echo "  --serve-kelda, -sv-k           Run kelda locally in docker (image from --build-kelda)"
  echo "  --debug-kelda, -dbg-k          Run kelda locally in docker with the node debugger attached (port 9229)"
  echo "  --set-local-ip, -s-lip         Re-detect and set LOCALIP to this machine's current IP"
  echo "                                 (this already runs automatically in every new terminal)"
  echo "  --view-local-ip, -v-lip        View the LOCALIP"
  echo "  --set-git-root, -s-git         Set MIMIR_GIT_ROOT_DIR to the current worktree"
  echo "                                 (this already happens automatically whenever you cd into a worktree)"
  echo "  --view-git-root, -v-git        View the MIMIR_GIT_ROOT_DIR"
  echo ""
  echo "--------------------------cleaning (current worktree only)--------------------------"
  echo "  --clean-pnpm-cache, -c-pnpm    Remove .build and prune unused packages from the shared pnpm store"
  echo "  --clean-node-modules, -c-nm    Remove all node_modules directories"
  echo "  --clean-build, -c-b            Remove all .build and .cache directories recursively"
  echo "  --clean-all, -c-all            Clean everything (pnpm cache + node_modules + build files)"
  echo ""
  echo "------------------------------------------------------------------"
  echo "  --help, -h                     Show help"
}

function mimir() {
  # `-w <name>` / `--worktree=<name>` selects the target worktree for this call only.
  local MIMIR_TARGET_WORKTREE=""
  case "$1" in
    -w | --worktree)
      if [ $# -lt 2 ]; then
        echo "Usage: mimir -w <worktree> <command>"
        return 1
      fi
      MIMIR_TARGET_WORKTREE="$2"
      shift 2
      ;;
    --worktree=*)
      MIMIR_TARGET_WORKTREE="${1#*=}"
      shift
      ;;
  esac

  # Accept GNU-style `--flag=value` in addition to the existing `--flag value` form.
  local opt="${1%%=*}"
  local arg="$2"
  if [[ "$1" == *=* ]]; then
    arg="${1#*=}"
  fi

  # These options don't need a resolved worktree.
  case "$opt" in
    "" | --help | -h)
      _mimir_help
      return
      ;;
    # Re-run manually if your IP/network changed since the terminal opened
    --set-local-ip | -s-lip)
      _mimir_set_local_ip
      return
      ;;
    --view-local-ip | -v-lip)
      echo "LOCALIP=$LOCALIP"
      return
      ;;
    --view-git-root | -v-git)
      echo "MIMIR_GIT_ROOT_DIR=$MIMIR_GIT_ROOT_DIR"
      return
      ;;
    --wt-list | -wl)
      git -C "$MIMIR_REPO" worktree list
      return
      ;;
    --wt-new | -wn)
      _mimir_worktree_new "$arg" "$3"
      return
      ;;
    --wt-go | -wg)
      _mimir_worktree_go "$arg"
      return
      ;;
    --wt-rm)
      _mimir_worktree_remove "$arg"
      return
      ;;
    --wt-prune)
      git -C "$MIMIR_REPO" worktree prune -v
      return
      ;;
  esac

  local root
  root=$(_mimir_root) || return 1
  # Every command below runs with the env vars pointing at the same worktree.
  export MIMIR_GIT_ROOT_DIR="$root"

  case "$opt" in
    --where | -wh)
      echo "worktree: $root ($(git -C "$root" branch --show-current))"
      ;;
    --set-git-root | -s-git)
      echo "MIMIR_GIT_ROOT_DIR=$MIMIR_GIT_ROOT_DIR"
      ;;
    --wt-link | -wln)
      _mimir_link_shared "$root"
      ;;

    # go to mimir path in terminal
    --go | --find | -f)
      cd "$root"
      ;;
    # go to kelda path in terminal
    --go-kelda | --find-kelda | -fk)
      cd "$KELDA_DIR"
      ;;

    # Open mimir in VS code
    --open | --code | -o)
      cd "$root" && code .
      ;;

    # Configure mimir stacks and sub-system
    --config | -c | --setting | -s)
      cd "$root" && npm run configure
      ;;

    # Run mimir app (extra arguments are passed to serve2)
    --run | -r)
      shift
      cd "$root" && npm run serve -- "$@"
      ;;

    # Run mimir app in Vue 2 mode without scheduled background tasks
    --run2 | -r2)
      shift
      cd "$root" && npm run serve2 -- --no-schedule "$@"
      ;;

    # Run mimir lint
    --lint | -lt)
      cd "$root" && npm run lint
      ;;

    # Run mimir validate (faster incremental alternative to --check)
    --validate | -vld)
      cd "$root" && pnpm run validate
      ;;

    # Run mimir check
    --check | -ck)
      cd "$root" && npm run check${arg:+:}${arg}
      ;;

    # Run mimir test
    --test | -t)
      cd "$root" && npm run test
      ;;

    # Run mimir quick-test
    --quick-test | -qt)
      cd "$root" && npm run quick-test
      ;;

    # Start docker containers used by tests
    --container-start | -cs)
      cd "$root" && npm run container-start
      ;;

    # Stop docker containers used by tests
    --container-stop | -cx)
      cd "$root" && npm run container-stop
      ;;

    # Check your branch is up to date / mergeable
    --branch-check | -bc)
      cd "$root" && npm run branch-check
      ;;

    # Build mimir (kelda + mtools)
    --build | -bld)
      cd "$root" && npm run build
      ;;

    # Run clientHookTestServer
    --hook | -hk)
      cd "$root" && npm run clientHookTestServer
      ;;

    # Run eslint only diff changes
    --eslint-diff | --lint-diff)
      local branch="${2:-$MIMIR_BASE_BRANCH}"
      local max_old_space="${3:-5120}"
      # Deleted files are excluded (--diff-filter=d): eslint fails on paths that no longer exist.
      cd "$root" && NODE_OPTIONS=--max-old-space-size=${max_old_space} npx eslint --format summary -- $(git diff "$branch" --name-only --diff-filter=d | grep -E '\.ts$|\.vue$')
      ;;

    # Deploy mimir function (run from inside the target service directory, e.g. server/core)
    --deploy-function | -df)
      if [ -z "$arg" ]; then
        echo "Missing <functionName> parameter for --deploy-function|-df"
      elif [ ! -f "$root/.env" ]; then
        echo "No .env found in $root. Run 'mimir -c' (or 'mimir -wln' to link the shared one)."
      elif [ ! -f "serverless.yml" ] && [ ! -f "serverless.ts" ]; then
        echo "Run this from inside the service directory you want to deploy (e.g. cd $root/server/core), then retry."
      else
        npx env-cmd -f "$root/.env" sls deploy -f "$arg" --verbose
      fi
      ;;

    ## Build api doc locally
    --build-doc | -bd)
      cd "$root/server/core" && npm run build-doc-local
      ;;

    ## install all dependencies (bootstraps pnpm via corepack if needed)
    --install | -i | --install2 | -i2)
      cd "$root" && no-dep/install-all
      ;;

    ## build mtools with local code
    --build-mtools | -bm)
      cd "$root/clients/mtools" && npm run build && npm link
      ;;

    ## build localstage and link
    --build-localstage | -bls)
      cd "$root/environments" && npm run build:tools && npm link
      ;;

    ## Build kelda dev tool with local code
    --build-kelda-tool | -bk-t)
      cd "$root/clients/kelda" && npm run build:tools && npm link
      ;;

    ## Build kelda with local code; --serve-kelda / --debug-kelda run the 'kelda:dev' image
    --build-kelda | -bk)
      cd "$root/clients/kelda" && pnpm build && pnpm build:docker-dev
      ;;

    ## Run kelda locally in docker
    --serve-kelda | -sv-k)
      cd "$root/clients/kelda" && pnpm run serve:kelda
      ;;

    ## Run kelda locally in docker with the node debugger attached
    --debug-kelda | -dbg-k)
      cd "$root/clients/kelda" && pnpm run debug:kelda
      ;;

    ## clean pnpm cache
    --clean-pnpm-cache | -c-pnpm)
      cd "$root" && _mimir_clean_pnpm_cache
      ;;

    ## clean node_modules
    --clean-node-modules | -c-nm)
      cd "$root" && _clean_directories "node_modules"
      ;;

    ## clean build files
    --clean-build | -c-b)
      cd "$root" && \
      _clean_directories ".build" && \
      _clean_directories ".cache"
      ;;

    ## clean all
    --clean-all | -c-all)
      cd "$root" && \
      _mimir_clean_pnpm_cache && \
      _clean_directories "node_modules" && \
      _clean_directories ".build" && \
      _clean_directories ".cache" && \
      echo "All cleaned!"
      ;;

    *)
      echo "Invalid option: $1. Need help? Use '--help' or '-h' for usage instructions."
      ;;
  esac
}


# ============================================================
# node-eat: set/view Node's --max-old-space-size
# ============================================================
function node-eat() {
  # Accept GNU-style `--flag=value` in addition to the existing `--flag value` form.
  local opt="${1%%=*}"
  local arg="$2"
  if [[ "$1" == *=* ]]; then
    arg="${1#*=}"
  fi

  case "$opt" in
    --me | --ram | -m)
      local value="${arg:-4096}" # default to 4096
      export NODE_OPTIONS="--max-old-space-size=$value"
      echo "Your NODE_OPTIONS: $NODE_OPTIONS"
      ;;

    --what | -q)
      echo "NODE_OPTIONS: $NODE_OPTIONS"
      ;;

    --help | -h)
      echo "Usage: node-eat [options]"
      echo
      echo "Options taking a value accept both 'node-eat --flag value' and 'node-eat --flag=value'."
      echo
      echo "Options:"
      echo "  --me, --ram, -m [value]  Set the NODE_OPTIONS max-old-space-size (default: 4096)"
      echo "  --what, -q               Display the current NODE_OPTIONS value"
      echo "  --help, -h               Show help"
      ;;

    *)
      echo "Invalid option: $1. Need help? Use '--help' or '-h' for usage instructions."
      ;;
  esac
}

# ============================================================
# Auto-set per-session env vars
#
# LOCALIP is detected once per terminal. MIMIR_GIT_ROOT_DIR starts at the
# worktree the terminal opens in (or the main one) and follows you whenever
# you cd into another worktree, so kelda tools always use the right source tree.
# ============================================================
_mimir_set_local_ip
_mimir_set_git_root

if [ -n "$ZSH_VERSION" ]; then
  autoload -Uz add-zsh-hook
  add-zsh-hook chpwd _mimir_chpwd_hook
elif [ -n "$BASH_VERSION" ]; then
  case ";$PROMPT_COMMAND;" in
    *";_mimir_chpwd_hook;"*) ;;
    *) PROMPT_COMMAND="_mimir_chpwd_hook${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
  esac
fi
