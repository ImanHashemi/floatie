#!/bin/bash
# worker-rm.sh — remove a worker: kill its tmux session, bring its Compose
# project down, and remove EVERY per-repo worktree + branch under
# ~/work/.worktrees/<name>/.
# Invoked as: limactl shell <vm> -- bash -s -- <name> [force] [confirm] < worker-rm.sh
#   $1 = worker name
#   $2 = "true" to continue past a failing workspace hook (default "false")
#   $3 = "check" to only run the preflight: exit 0 when nothing is at risk, or list
#        the findings, print their fingerprint on stdout and exit 3. Passing that
#        fingerprint back confirms exactly that list; any later change voids it.
#        This script arrives on stdin, so the question itself is asked on the host.
#
# A workspace may ship ~/work/stack/hooks/worker-rm. It runs after preservation
# preflight (Phase 1c), including for known orphans with preserved owned branches.
# A session name alone does not authorize orphan teardown.
#
# The worker's repos are enumerated from the filesystem; the main repo for each
# worktree is ~/work/<repo> (same basename). Refuses the WHOLE operation if ANY
# worktree is dirty, unpushed, extra or unknown (guards all before removing any).
# A person can confirm the first three; unknown state is never confirmable.
#
# Deletes exactly one branch per repo: worker/<name>, the branch worker-init.sh
# created. It is kept while it has unpushed commits. Once preserved, it is deleted even if the agent switched branches,
# since worker-init REUSES an existing worker/<name>. Any other branch a worktree ended
# up on is reported and kept. Compose teardown establishes provenance first and
# omits -v in built-in teardown; the workspace hook may delete named volumes.
set -euo pipefail

WORKER_NAME="${1:-}"
FORCE="${2:-false}"   # "true": continue past a failing workspace hook
CONFIRM="${3:-}"
[ -n "$WORKER_NAME" ] || { echo "error: worker name is required" >&2; exit 1; }

# ── Worker-name validation (defense in depth) ─────────────────────────────────
if ! printf '%s' "$WORKER_NAME" | grep -qE '^[a-z0-9][a-z0-9_-]{0,62}$'; then
  echo "error: invalid worker name '$WORKER_NAME'" >&2
  exit 1
fi

if [ -n "$CONFIRM" ] && [ "$CONFIRM" != check ] &&
   ! printf '%s' "$CONFIRM" | grep -qxE '[0-9a-f]{40}|[0-9a-f]{64}'; then
  echo "error: invalid confirmation" >&2
  exit 1
fi

# Reserved worker names — both would make a worker collide with the main session:
#   stack  the workspace stack's own compose project. The main session exports no
#          COMPOSE_PROJECT_NAME, so compose derives the project from ~/work/stack's basename;
#          a worker of that name makes the ~/work/stack provenance exemption match the main
#          session's stack and tear it down.
#   main   the main tmux session's own name. `floatie worker main` would attach you to the
#          main session rather than create a worker, and `floatie worker-rm main` would kill
#          it. (A workspace may also key its own per-worker state on this name.)
case "$WORKER_NAME" in
  stack|main) echo "error: '$WORKER_NAME' is a reserved worker name" >&2; exit 1 ;;
esac

# ── The workspace teardown hook ───────────────────────────────────────────────
# A workspace may ship `stack/hooks/worker-rm`. It runs with the worker name, from
# ~/work/stack, so it can tear down whatever the worker's stack created that floatie
# deliberately does not touch (named volumes, built images, the workspace's own
# bookkeeping). floatie does not interpret it — it only decides WHEN it runs: after
# the safety gate, before anything is removed.
#
# The contract a workspace can rely on:
#   argv   $1 = worker name
#   cwd    ~/work/stack
#   stdin  is /dev/null — the hook is non-interactive and must never prompt
#   env    FLOATIE_WORKER, FLOATIE_FORCE, plus whatever worker-rm itself inherited.
#          ~/.env.secrets is NOT sourced: floatie cannot know what a hook needs and will
#          not hand every workspace secret to arbitrary code by default — a hook that
#          needs them sources the file itself
#   exit   non-zero aborts worker-rm unless force=true; hook effects may remain
run_workspace_hook() {
  local HOOK="$HOME/work/stack/hooks/worker-rm"
  [ -f "$HOOK" ] || { HOOK_PHASE="absent"; return 0; }
  # Say so rather than skipping in silence: a hook that lost its +x (a fresh checkout, a
  # copy, an editor) looks exactly like no hook at all, and the stack it was meant to tear
  # down then leaks with nothing in the output to explain why. Not fatal — removal proceeds.
  if [ ! -x "$HOOK" ]; then
    echo "WARN: $HOOK exists but is not executable — skipping"
    HOOK_PHASE="skipped (not executable)"
    return 0
  fi
  echo "==> running workspace hook: $HOOK $WORKER_NAME"
  # </dev/null is load-bearing: floatie streams THIS script into `bash -s` on stdin, so
  # an inherited stdin is the unread remainder of worker-rm.sh — a hook that reads it
  # (read, ssh, sudo, cat) consumes the rest of the script and worker-rm exits 0 having
  # removed nothing.
  HOOK_PHASE="attempted (effects possible)"
  if ! (cd "$HOME/work/stack" && \
        FLOATIE_WORKER="$WORKER_NAME" FLOATIE_FORCE="$FORCE" \
        "$HOOK" "$WORKER_NAME" </dev/null); then
    if [ "$FORCE" = "true" ]; then
      echo "WARN: workspace hook failed — continuing because force=true" >&2
    else
      echo "error: workspace hook '$HOOK $WORKER_NAME' failed." >&2
      echo "       Hook effects may remain. Fix the stack, or continue with: floatie worker-rm $WORKER_NAME true" >&2
      exit 1
    fi
  else
    HOOK_PHASE="completed"
  fi
}

WORKER_DIR="$HOME/work/.worktrees/$WORKER_NAME"

FLOATIE_BRANCH="worker/$WORKER_NAME"
WTS=() REPOS=() DIRTY=() HEAD_TIPS=() HEAD_BACKUPS=() OWNED_TIPS=() OWNED_BACKUPS=()
HOOK_PHASE="pending" TERMINAL_PHASE="pending" STACK_PHASE="pending" PARENT_PHASE="pending"
COMPLETED="" REMAINING="" FAILED=0

report_phases() {
  local result=$?
  if [ "$result" -ne 0 ]; then
    echo "error: worker '$WORKER_NAME' removal incomplete; effects are not rolled back." >&2
  fi
  echo "==> completed/attempted phases: hook=$HOOK_PHASE; terminal=$TERMINAL_PHASE; stack=$STACK_PHASE; parent=$PARENT_PHASE"
  [ -z "$COMPLETED" ] || printf '==> completed: %s\n' "$COMPLETED"
  if [ "$result" -ne 0 ]; then
    echo "==> remaining: ${REMAINING:-unfinished phases above; inspect saved worktrees and owned branches before retrying}"
  fi
}
[ "$CONFIRM" = check ] || trap report_phases EXIT

# ── What the preflight found ──────────────────────────────────────────────────
# ITEMS can be confirmed: each is shown to the person, and FACTS pins the exact
# state it describes. REFUSALS are states nobody can judge from a list, so they
# always stop the removal.
ITEMS=() REFUSALS=() FACTS=""
add_item() { ITEMS+=("$1"); FACTS="$FACTS$1"$'\n'"$2"$'\n'; }
refuse() { REFUSALS+=("$1"); }

# Names and commit subjects come from the worker. Drop control characters so they
# cannot redraw the list a person is about to confirm.
plain() { LC_ALL=C tr -d '\000-\011\013-\037\177'; }

# First lines of a list, indented, with a count of what was left out.
excerpt() {
  local text="$1" line="" shown=0 total=0
  while IFS= read -r line; do
    total=$((total + 1))
    [ "$total" -gt 20 ] || { printf '\n         %s' "$line"; shown=$total; }
  done <<< "$text"
  [ "$total" -le "$shown" ] || printf '\n         ... and %s more' "$((total - shown))"
}

show_findings() {
  local entry="" number=0
  {
    echo "Can't remove worker '$WORKER_NAME' cleanly:"
    for entry in ${ITEMS[@]+"${ITEMS[@]}"}; do
      number=$((number + 1))
      printf '\n  %s. %s\n' "$number" "$entry"
    done
    if [ "${#REFUSALS[@]}" -gt 0 ]; then
      printf '\n  Must be fixed by hand first:\n'
      for entry in "${REFUSALS[@]}"; do printf '  - %s\n' "$entry"; done
    fi
    echo
  } | plain >&2
}

# Resolve local preservation evidence without treating a failed probe as zero.
# Sets REF_TIP and REF_EVIDENCE; the latter records the exact backup refs/tips.
# Returns 0 when backed up, 2 when readable but not known to be pushed (REF_NOTE
# and REF_EXCLUDES describe it), 1 when the state is unknown.
check_ref_preserved() {
  local repo="$1" ref="$2" branch="" refs="" upstream="" name="" value="" count="" tip="" gone=false log=""
  REF_TIP="" REF_EVIDENCE="" REF_NOTE="" REF_EXCLUDES=()
  REF_TIP=$(git -C "$repo" rev-parse --verify "$ref^{commit}" 2>/dev/null) || return 1
  if [ "$ref" = HEAD ]; then
    if branch=$(git -C "$repo" symbolic-ref --quiet HEAD 2>/dev/null); then
      :
    else
      [ "$?" -eq 1 ] || return 1  # 1 is detached; any other failure is unknown.
    fi
  else
    branch="$ref"
  fi
  if [ -n "$branch" ]; then
    refs=$(git -C "$repo" for-each-ref --format='%(refname) %(upstream)' "$branch" 2>/dev/null) || return 1
    while read -r name value; do
      [ "$name" != "$branch" ] || upstream="$value"
    done <<< "$refs"
  fi
  refs=""
  if [ -n "$upstream" ]; then
    # An upstream that no longer exists is a deleted remote branch, not a read error.
    refs=$(git -C "$repo" for-each-ref --format='%(refname)' "$upstream" 2>/dev/null) || return 1
    [ -n "$refs" ] || gone=true
  fi
  if [ -z "$refs" ]; then
    refs=$(git -C "$repo" for-each-ref --format='%(refname)' refs/remotes/ 2>/dev/null) || return 1
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    tip=$(git -C "$repo" rev-parse --verify "$name^{commit}" 2>/dev/null) || return 1
    REF_EXCLUDES+=("^$tip")
    REF_EVIDENCE="${REF_EVIDENCE}${name}=${tip};"
  done <<< "$refs"
  count=$(git -C "$repo" rev-list --count "$REF_TIP" ${REF_EXCLUDES[@]+"${REF_EXCLUDES[@]}"} -- 2>/dev/null) || return 1
  if [ "$count" = 0 ] && [ "$gone" = false ] && [ "${#REF_EXCLUDES[@]}" -gt 0 ]; then return 0; fi
  REF_NOTE="$count unpushed commit(s)"
  [ "$gone" = false ] || REF_NOTE="$REF_NOTE, its branch was deleted on the remote"
  if [ "$count" != 0 ]; then
    log=$(git -C "$repo" log --no-color --no-decorate --no-show-signature --format='%h %s' \
      "$REF_TIP" ${REF_EXCLUDES[@]+"${REF_EXCLUDES[@]}"} -- 2>/dev/null) || return 1
    REF_LOG=$(excerpt "$log")
  else
    REF_LOG=""
  fi
  return 2
}

# Enumerate rather than collapsing show-ref errors into "branch absent".
# Same return codes as check_ref_preserved; an absent branch leaves OWNED_TIP empty.
owned_branch_tip() {
  local repo="$1" branch="$2" refs="" ref="" result=0
  OWNED_TIP="" OWNED_EVIDENCE="" OWNED_PUSHED=true
  refs=$(git -C "$repo" for-each-ref --format='%(refname)' "refs/heads/$branch" 2>/dev/null) || return 1
  while IFS= read -r ref; do
    [ "$ref" = "refs/heads/$branch" ] || continue
    check_ref_preserved "$repo" "$ref" || result=$?
    [ "$result" -ne 1 ] || return 1
    OWNED_TIP="$REF_TIP" OWNED_EVIDENCE="$REF_EVIDENCE"
    [ "$result" -eq 0 ] || OWNED_PUSHED=false
  done <<< "$refs"
  return "$result"
}

# Hash everything uncommitted: index, tracked changes, untracked files and links.
# Names and sizes are not enough, since an agent can edit a file already on the list.
dirty_hash() (
  set -o pipefail
  cd "$1" || exit 1
  {
    git ls-files -s | git hash-object --stdin || exit 1
    git diff --no-ext-diff --no-textconv --no-color --binary HEAD | git hash-object --stdin || exit 1
    git ls-files -z --others --exclude-standard | git hash-object --stdin || exit 1
    git ls-files -z --others --exclude-standard |
      while IFS= read -r -d '' file; do [ -L "$file" ] || printf '%s\0' "$file"; done |
      xargs -0 git hash-object --no-filters -- /dev/null || exit 1
    git ls-files -z --others --exclude-standard |
      while IFS= read -r -d '' file; do
        [ ! -L "$file" ] || readlink "./$file" || exit 1
      done || exit 1
  } 2>/dev/null | git hash-object --stdin
)

# Confirm the exact registered worktree belongs to the expected main clone, then
# describe what removing it would lose. Returns 1 with WHY set when that cannot be
# known. Otherwise WT_NOTES holds the findings (empty when clean and pushed),
# WT_DIRTY a hash of uncommitted content (empty when none).
inspect_worktree() {
  local wt="$1" repo="$2" branch="$3" listing="" status="" common="" main_common="" top="" result=0
  local matches="" gitdir="" backlink="" backlink_dir="" index_entries="" entry="" head="" lost="" files=""
  WHY="unregistered or unknown Git state" WT_NOTES="" WT_DIRTY=""
  [ -d "$wt" ] && [ ! -L "$wt" ] && [ -f "$wt/.git" ] && [ ! -L "$wt/.git" ] || return 1
  [ -d "$repo" ] && [ ! -L "$repo" ] || return 1
  listing=$(git -C "$repo" worktree list --porcelain 2>/dev/null) || return 1
  matches=$(printf '%s\n' "$listing" | grep -cxF "worktree $wt") || return 1
  [ "$matches" = 1 ] || return 1
  common=$(git -C "$wt" rev-parse --git-common-dir 2>/dev/null) || return 1
  main_common=$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null) || return 1
  common=$(cd "$wt" && cd "$common" && pwd -P) || return 1
  main_common=$(cd "$repo" && cd "$main_common" && pwd -P) || return 1
  [ "$common" = "$main_common" ] || return 1
  # Common storage is shared by siblings; HEAD/index must come from this exact
  # registration, with a backlink to this worktree's .git file.
  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  gitdir=$(cd "$gitdir" && pwd -P) || return 1
  [ "${gitdir%/*}" = "$common/worktrees" ] || return 1
  [ -f "$gitdir/gitdir" ] && [ ! -L "$gitdir/gitdir" ] || return 1
  backlink=$(cat "$gitdir/gitdir") || return 1
  case "$backlink" in /*) ;; *) backlink="$gitdir/$backlink" ;; esac
  backlink_dir=$(cd "${backlink%/*}" && pwd -P) || return 1
  [ "$backlink_dir/${backlink##*/}" = "$wt/.git" ] || return 1
  top=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ "$top" = "$wt" ] || return 1
  # -v uses lowercase tags for assume-unchanged and S/s for skip-worktree.
  # These can hide real edits from both status and removal. Refuse as unknown;
  # never clear the flags or otherwise rewrite the user's index to inspect it.
  index_entries=$(git -C "$wt" ls-files -v 2>/dev/null) || return 1
  while IFS= read -r entry; do
    # Letters spelled out: under bash 3.2 with a UTF-8 locale, [a-z] also matches uppercase.
    case "$entry" in [abcdefghijklmnopqrstuvwxyzS]" "*)
      WHY="has index flags that can hide tracked changes"
      return 1 ;;
    esac
  done <<< "$index_entries"
  status=$(GIT_OPTIONAL_LOCKS=0 git -C "$wt" -c core.quotePath=true status --porcelain --untracked-files=all 2>/dev/null) || return 1
  if [ -n "$status" ]; then
    # Status reports another repository as one directory. Its own commits and edits
    # would go too, and nothing here has checked them.
    while IFS= read -r entry; do
      case "$entry" in '?? '*/|'?? '*/\")
        WHY="contains another Git repository or worktree that was not checked: ${entry#\?\? }"
        return 1 ;;
      esac
    done <<< "$status"
    index_entries=$(git -C "$wt" ls-files -s 2>/dev/null) || return 1
    case $'\n'"$index_entries" in *$'\n160000 '*)
      WHY="has uncommitted changes and submodules, which are not checked"
      return 1 ;;
    esac
    WT_DIRTY=$(dirty_hash "$wt") || { WHY="has uncommitted files that cannot be read"; return 1; }
    [ -n "$WT_DIRTY" ] || return 1
    files=$(printf '%s\n' "$status" | grep -c .) || return 1
    WT_NOTES="${WT_NOTES}"$'\n'"     $files uncommitted file(s), WILL BE LOST:$(excerpt "$status")"
  fi
  check_ref_preserved "$wt" HEAD || result=$?
  [ "$result" -ne 1 ] || return 1
  HEAD_TIP="$REF_TIP" HEAD_EVIDENCE="$REF_EVIDENCE"
  if [ "$result" -eq 2 ]; then
    head=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || head=""
    if [ -z "$head" ]; then
      lost=$(git -C "$wt" rev-list --count HEAD ${REF_EXCLUDES[@]+"${REF_EXCLUDES[@]}"} \
        --not --branches --tags -- 2>/dev/null) || return 1
      if [ "$lost" = 0 ]; then
        WT_NOTES="${WT_NOTES}"$'\n'"     ${REF_NOTE}; kept on another branch or tag:$REF_LOG"
      else
        WT_NOTES="${WT_NOTES}"$'\n'"     ${REF_NOTE}; $lost on no branch, WILL BE LOST:$REF_LOG"
      fi
    elif [ "$head" != "$branch" ]; then  # Floatie's own branch is reported per repository.
      WT_NOTES="${WT_NOTES}"$'\n'"     ${REF_NOTE}; kept on branch $head:$REF_LOG"
    fi
  fi
  result=0
  owned_branch_tip "$repo" "$branch" || result=$?
  [ "$result" -ne 1 ]
}

# Check registrations as well as directories: a missing/unreadable worktree must
# not disappear from the inventory and let teardown proceed on a partial set.
# Floatie creates one worktree per repository, named after it; any other
# registration below the worker is an extra one an agent added.
check_registered_inventory() {
  local worker_dir="$1" owned_branch="$2" entries="" repo="" listing="" line="" registered="" result=0
  local extras="" kinds=""
  KNOWN_ORPHAN=false WTS=() REPOS=()
  entries=$(find "$HOME/work" -mindepth 1 -maxdepth 1 -type d ! -name '.worktrees' -print 2>/dev/null) || return 1
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    [ -e "$repo/.git" ] || [ -L "$repo/.git" ] || continue
    listing=$(git -C "$repo" worktree list --porcelain 2>/dev/null) || {
      refuse "${repo##*/}: cannot list its worktrees"
      continue
    }
    while IFS= read -r line; do
      case "$line" in
        "worktree $worker_dir"|"worktree $worker_dir/"*)
          registered="${line#worktree }"
          if [ ! -d "$registered" ] || [ -L "$registered" ]; then
            refuse "${repo##*/}: worktree is registered but its folder is missing: $registered"
          elif [ "$registered" = "$worker_dir/${repo##*/}" ]; then
            kinds="$kinds$registered"$'\t'"$repo"$'\n'
          else
            extras="$extras$registered"$'\t'"$repo"$'\n'
          fi ;;
      esac
    done <<< "$listing"
    result=0
    owned_branch_tip "$repo" "$owned_branch" || result=$?
    case "$result" in
      1) refuse "${repo##*/}: cannot tell whether branch $owned_branch is pushed" ;;
      2) add_item "${repo##*/}: branch $owned_branch"$'\n'"     ${REF_NOTE}; the branch is kept:$REF_LOG" "$OWNED_TIP" ;;
    esac
    [ -z "$OWNED_TIP" ] || KNOWN_ORPHAN=true
  done <<< "$entries"
  # Extras first, deepest first: one may sit inside another worktree.
  extras=$(printf '%s' "$extras" | LC_ALL=C sort -r) || return 1
  while IFS=$'\t' read -r registered repo; do
    [ -n "$registered" ] || continue
    WTS+=("$registered") REPOS+=("$repo")
  done <<< "$extras"$'\n'"$kinds"
}

# All filesystem candidates must be recognized, including hidden parent entries.
# These snapshots authorize only this invocation and are checked again at removal.
preflight_worker() {
  local worker_dir="$1" owned_branch="$2" entries="" entry="" wt="" name="" extra="" known="" i=0
  [ ! -L "$HOME/work/.worktrees" ] && [ ! -L "$worker_dir" ] || return 1
  [ -d "$worker_dir" ] && [ -r "$worker_dir" ] && [ -x "$worker_dir" ] || return 1
  check_registered_inventory "$worker_dir" "$owned_branch" || return 1
  entries=$(find "$worker_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null) || return 1
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    known=false
    for wt in ${WTS[@]+"${WTS[@]}"}; do [ "$wt" != "$entry" ] || known=true; done
    [ "$known" = true ] || refuse "${entry##*/}: not a worktree of a repository in ~/work"
  done <<< "$entries"
  for ((i=0; i<${#WTS[@]}; i++)); do
    wt="${WTS[$i]}" name="${WTS[$i]#"$worker_dir"/}" extra=""
    [ "$wt" = "$worker_dir/${REPOS[$i]##*/}" ] || extra=" (extra worktree of ${REPOS[$i]##*/})"
    HEAD_TIP="" HEAD_EVIDENCE="" OWNED_TIP="" OWNED_EVIDENCE=""
    if ! inspect_worktree "$wt" "${REPOS[$i]}" "$owned_branch"; then
      refuse "$name: $WHY"
    elif [ -n "$WT_NOTES" ]; then
      add_item "$name$extra$WT_NOTES" "$HEAD_TIP $WT_DIRTY"
    elif [ -n "$extra" ]; then
      add_item "$name$extra"$'\n'"     nothing uncommitted" "$HEAD_TIP"
    fi
    DIRTY+=("$WT_DIRTY")
    HEAD_TIPS+=("$HEAD_TIP") HEAD_BACKUPS+=("$HEAD_EVIDENCE")
    OWNED_TIPS+=("$OWNED_TIP") OWNED_BACKUPS+=("$OWNED_EVIDENCE")
  done
  # An empty directory is not ownership evidence; only a preserved owned branch
  # can authorize the known-orphan path when no recognized worktrees remain.
  [ "${#WTS[@]}" -gt 0 ] || [ "$KNOWN_ORPHAN" = true ]
}

# With no saved directory, a preserved owned branch identifies a known orphan.
# A terminal name alone never grants permission to stop an unrelated session.
preflight_orphan() {
  [ ! -e "$WORKER_DIR" ] && [ ! -L "$WORKER_DIR" ] && [ ! -L "$HOME/work/.worktrees" ] || return 1
  check_registered_inventory "$WORKER_DIR" "$FLOATIE_BRANCH" || return 1
  [ "$KNOWN_ORPHAN" = true ]
}

if [ -d "$WORKER_DIR" ]; then
  preflight_worker "$WORKER_DIR" "$FLOATIE_BRANCH" || {
    show_findings
    echo "error: preservation preflight failed; repair or preserve the worker before removal." >&2
    exit 1
  }
else
  preflight_orphan || {
    echo "error: unknown worker or unsafe orphan '$WORKER_NAME'; session name alone is not ownership." >&2
    exit 1
  }
fi

if [ "${#REFUSALS[@]}" -gt 0 ]; then
  show_findings
  echo "error: preservation preflight failed; repair or preserve the worker before removal." >&2
  exit 1
fi
if [ "${#ITEMS[@]}" -gt 0 ]; then
  FINGERPRINT=$(printf '%s' "$FACTS" | git hash-object --stdin) || exit 1
  if [ "$CONFIRM" = "$FINGERPRINT" ]; then
    echo "==> removal confirmed for the listed items"
  else
    show_findings
    if [ "$CONFIRM" = check ]; then
      printf '%s\n' "$FINGERPRINT"
      exit 3
    elif [ -n "$CONFIRM" ]; then
      echo "error: the worker changed after you confirmed. Nothing was removed; run the command again to review it." >&2
    else
      echo "error: nothing was removed. Save the work, or run 'floatie worker-rm $WORKER_NAME' in a terminal on the host to confirm." >&2
    fi
    exit 1
  fi
fi
[ "$CONFIRM" != check ] || exit 0

if [ "${#WTS[@]}" -eq 0 ]; then
  echo "==> known orphan '$WORKER_NAME'; no saved worktrees, owned branches retained"
  run_workspace_hook
  if tmux has-session -t "=$WORKER_NAME" 2>/dev/null; then
    TERMINAL_PHASE="attempted"
    tmux kill-session -t "=$WORKER_NAME"
  fi
  TERMINAL_PHASE="completed" STACK_PHASE="delegated to hook" PARENT_PHASE="absent"
  [ ! -d "$WORKER_DIR" ] || PARENT_PHASE="retained"
  exit 0
fi

# ── Phase 1c: workspace teardown hook ─────────────────────────────────────────
# Here — after the safety gate, before anything is removed. That ordering also matters
# for Phase 2b below: a hook that removes the project leaves provenance nothing to
# refuse. When it does not — it failed and force=true carried us past it, or it tore
# down something else — the project is still up under this worker's name from
# ~/work/stack, and Phase 2b recognises that dir as ours and brings it down itself.
run_workspace_hook

# ── Phase 2: kill the tmux session once ───────────────────────────────────────
if tmux has-session -t "=$WORKER_NAME" 2>/dev/null; then
  echo "==> killing tmux session '$WORKER_NAME'"
  TERMINAL_PHASE="attempted"
  tmux kill-session -t "=$WORKER_NAME"
fi

TERMINAL_PHASE="completed"

# ── Phase 2b: bring the worker's compose stack down ──────────────────────────
# worker-init.sh exports COMPOSE_PROJECT_NAME=<name>, so a worker's stack is its
# own compose project. Removing the worktrees without stopping it strands the
# containers, which go on holding their published host ports indefinitely — the
# very collision issue #33 is about, arriving via a cleanup gap.
#
# Provenance first. `docker compose -p <name>` targets a project by NAME alone,
# and a stack started outside a worker takes its project name from its
# directory basename — so without this check `worker-rm api` would tear down a
# stack brought up in ~/work/api. Every container in the project must live under
# this worker's directory or in ~/work/stack; anything else and we refuse
# Compose/worktree cleanup. Earlier hook and terminal effects may already remain.
#
# Ordering and fatality are the same argument: containers can bind-mount the
# worktree, so teardown runs first, and if it fails we stop. Leaving the
# worktrees is recoverable by re-running; deleting them out from under live
# containers is not, and would leave those containers holding host ports with a
# vanished mount source — worse than doing nothing.
#
# Built-in teardown omits -v. The earlier workspace hook may delete named
# volumes; this step alone does not promise their survival.
if command -v docker >/dev/null 2>&1; then
  FOREIGN=""
  if ! COMPOSE_DIRS=$(docker ps -a --filter "label=com.docker.compose.project=$WORKER_NAME" \
      --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null); then
    echo "error: compose ownership probe failed; stack and worktrees retained." >&2
    exit 1
  fi
  while IFS= read -r WD; do
    [ -n "$WD" ] || continue
    case "$WD" in
      "$WORKER_DIR"|"$WORKER_DIR"/*) ;;
      # floatie places the workspace stack at ~/work/stack itself, and the project
      # name is the worker name floatie exported — so a project of THIS name running
      # from THAT dir is this worker's by construction, not a stranger's. Without
      # this, force=true dead-ends: the hook failed, so the containers are still up,
      # and floatie would refuse to stop them while advising the operator to go stop
      # a stack that is the worker's own.
      "$HOME/work/stack") ;;
      *) FOREIGN="${FOREIGN}${FOREIGN:+, }$WD" ;;
    esac
  done <<< "$COMPOSE_DIRS"

  if [ -n "$FOREIGN" ]; then
    echo "error: compose project '$WORKER_NAME' has containers outside $WORKER_DIR and not in $HOME/work/stack:" >&2
    echo "         $FOREIGN" >&2
    echo "       That project was not created by this worker, so it is not ours to stop." >&2
    echo "       Worktrees are retained; hook and terminal effects may already have occurred." >&2
    exit 1
  fi

  # Unconditional: `down` needs neither a compose file nor a running container,
  # and it also removes the project network. Gating it on a running container
  # would skip a stopped or crashed project and leak both.
  echo "==> bringing down compose project '$WORKER_NAME'"
  STACK_PHASE="attempted (effects possible)"
  docker compose -p "$WORKER_NAME" down --remove-orphans || {
    echo "error: 'docker compose -p $WORKER_NAME down' failed." >&2
    echo "       Refusing to remove the worktrees — containers may still bind-mount them." >&2
    echo "       Hook, terminal and stack effects may remain. Fix the stack and re-run." >&2
    exit 1
  }
  STACK_PHASE="completed"
else
  STACK_PHASE="skipped (docker unavailable)"
  echo "==> docker not available — skipping compose teardown"
fi

# ── Phase 3: recheck each worktree immediately before removal ────────────────
for ((I=0; I<${#WTS[@]}; I++)); do
  WT="${WTS[$I]}"
  REPO_NAME="${WT#"$WORKER_DIR"/}"
  REPO_PATH="${REPOS[$I]}"
  if ! inspect_worktree "$WT" "$REPO_PATH" "$FLOATIE_BRANCH" || [ "$WT_DIRTY" != "${DIRTY[$I]}" ] ||
     [ "$HEAD_TIP" != "${HEAD_TIPS[$I]}" ] || [ "$HEAD_EVIDENCE" != "${HEAD_BACKUPS[$I]}" ] ||
     [ "$OWNED_TIP" != "${OWNED_TIPS[$I]}" ] || [ "$OWNED_EVIDENCE" != "${OWNED_BACKUPS[$I]}" ]; then
    echo "error: [$REPO_NAME] preservation evidence changed or unavailable; worktree and branch retained." >&2
    REMAINING="$REMAINING [$REPO_NAME] worktree and branch;"
    FAILED=1
    continue
  fi
  WT_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null) || WT_BRANCH=""
  echo "==> [$REPO_NAME] removing worktree $WT"
  # Force only for the uncommitted content that was confirmed. Once, not twice: a
  # locked worktree still refuses.
  if ! git -C "$REPO_PATH" worktree remove ${WT_DIRTY:+--force} "$WT"; then
    echo "error: [$REPO_NAME] worktree removal failed; path and branch retained (check worktree locks)." >&2
    REMAINING="$REMAINING [$REPO_NAME] worktree and branch;"
    FAILED=1
    continue
  fi
  COMPLETED="$COMPLETED [$REPO_NAME] worktree;"

  if [ -n "$WT_BRANCH" ] && [ "$WT_BRANCH" != "$FLOATIE_BRANCH" ]; then
    echo "==> [$REPO_NAME] worktree was on '$WT_BRANCH' — not floatie's branch, left in place"
  fi

  # The owned branch goes with the last of this repository's worktrees.
  LAST=true
  for ((J=I+1; J<${#WTS[@]}; J++)); do [ "${REPOS[$J]}" != "$REPO_PATH" ] || LAST=false; done
  [ "$LAST" = true ] || continue
  if [ "$OWNED_PUSHED" = false ]; then
    echo "==> [$REPO_NAME] branch '$FLOATIE_BRANCH' has unpushed commits — left in place"
    continue
  fi

  # The hook, another process, or removal itself may have changed branch evidence.
  # Only delete after successful removal and another matching preservation probe.
  if ! owned_branch_tip "$REPO_PATH" "$FLOATIE_BRANCH" ||
     [ "$OWNED_TIP" != "${OWNED_TIPS[$I]}" ] || [ "$OWNED_EVIDENCE" != "${OWNED_BACKUPS[$I]}" ]; then
    echo "error: [$REPO_NAME] branch evidence changed or unavailable; retained '$FLOATIE_BRANCH'." >&2
    REMAINING="$REMAINING [$REPO_NAME] owned branch;"
    FAILED=1
  elif [ -n "$OWNED_TIP" ]; then
    if git -C "$REPO_PATH" branch -D "$FLOATIE_BRANCH" >/dev/null 2>&1; then
      echo "==> [$REPO_NAME] branch '$FLOATIE_BRANCH' deleted"
      COMPLETED="$COMPLETED [$REPO_NAME] owned branch;"
    else
      echo "error: [$REPO_NAME] could not delete '$FLOATIE_BRANCH'; retained (checked out elsewhere?)." >&2
      REMAINING="$REMAINING [$REPO_NAME] owned branch;"
      FAILED=1
    fi
  fi
done

# Never hide partial failure or delete unexpected parent files with recursive removal.
if rmdir "$WORKER_DIR" 2>/dev/null; then
  PARENT_PHASE="completed"
else
  PARENT_PHASE="retained"
  REMAINING="$REMAINING parent directory (not empty or unavailable);"
  FAILED=1
fi
[ "$FAILED" -eq 0 ] || exit 1
echo "==> worker '$WORKER_NAME' removed"
