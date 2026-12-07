#!/usr/bin/env zsh
# ---
# label: TEST
# role: tests for zsh/.local/bin/lane-tidy. Each test builds a throwaway repo with worktree
#   lanes under a temp dir and runs the script against it with a fake gh and a fake docker.
# invariants:
#   - Not a stow package: nothing under tests/ is linked into ~. Run it by hand:
#     `zsh tests/lane-tidy.test.zsh` (KEEP=1 keeps the temp dir; ONLY=<name> runs one test).
#   - Touches nothing outside its temp dir. HOME (so the registry and the colima socket
#     path), gh and docker are fakes; git runs with no global or system config.
#   - The fake docker speaks only the commands lane-tidy uses and exits 64 on anything else,
#     so a new docker call in the script has to be added here too.
# gotchas:
#   - The real docker and gh are never run, so label filters and gh's JSON are only as true
#     as the fakes. Check a change to either against the real tool by hand.
# last-touched: 2026-12-07
# ---
emulate -R zsh

here=${0:A:h}
script=${LANE_TIDY:-$here/../zsh/.local/bin/lane-tidy}
root=$(mktemp -d "${TMPDIR:-/tmp}/lane-tidy-test.XXXXXX") || exit 1
root=${root:A}
[[ -n ${KEEP:-} ]] && print -r -- "temp dir: $root" || trap 'rm -rf "$root"' EXIT

# ---- fakes ------------------------------------------------------------------------------
mkdir -p $root/bin
cat > $root/bin/gh <<'EOF'
#!/bin/zsh
# Fake gh. State: $FAKE_STATE/gh/{default-branch,fail,fail-pr,pr/<branch with / as _>.json}
print -r -- "$*" >> $FAKE_STATE/gh.log
[[ -e $FAKE_STATE/gh/fail || ( $1 == pr && -e $FAKE_STATE/gh/fail-pr ) ]] && { print -u2 "error connecting to api.github.com"; exit 1 }
case "$1 $2" in
  "repo view") cat $FAKE_STATE/gh/default-branch ;;
  "pr list")
    head=''
    while (( $# )); do [[ $1 == --head ]] && { head=$2; shift 2; continue }; shift; done
    f=$FAKE_STATE/gh/pr/${head//\//_}.json
    [[ -f $f ]] && cat $f || print '[]' ;;
  *) print -u2 "fake gh: unexpected $*"; exit 64 ;;
esac
EOF
cat > $root/bin/docker <<'EOF'
#!/bin/zsh
# Fake docker. State: $FAKE_STATE/docker/<daemon>/{up,sticky,containers/,networks/,volumes/}.
# $FAKE_STATE/docker-hook, when present, is sourced on every call: a test's way to make
# something else happen mid-run.
# A resource is a file whose first line is its compose project; a container's second line
# is its working_dir label.
print -r -- "$*" >> $FAKE_STATE/docker.log
[[ -r $FAKE_STATE/docker-hook ]] && source $FAKE_STATE/docker-hook
[[ -n ${DOCKER_HOST:-}${DOCKER_CONTEXT:-} ]] && { print -u2 "fake docker: DOCKER_HOST or DOCKER_CONTEXT leaked in"; exit 64 }
daemon=default
while (( $# )); do
  case $1 in
    --context) daemon=$2; shift 2 ;;
    -H) [[ $2 == unix://$HOME/.colima/default/docker.sock ]] && daemon=colima || daemon=nohost; shift 2 ;;
    *) break ;;
  esac
done
d=$FAKE_STATE/docker/$daemon
if [[ $1 == context ]]; then [[ $2 == inspect && -d $FAKE_STATE/docker/$3 ]]; exit $?; fi
[[ -e $d/up ]] || { print -u2 "Cannot connect to the Docker daemon"; exit 1 }
proj=''
for a in "$@"; do [[ $a == label=com.docker.compose.project=* ]] && proj=${a#label=com.docker.compose.project=}; done
of() { local f; for f in $d/$1/*(N); do [[ $(head -1 $f) == $proj ]] && print -r -- ${f:t}; done; return 0 }
need_filter() { [[ -n $proj ]] || { print -u2 "fake docker: no project filter in: $*"; exit 64 } }
case $1 in
  info) exit 0 ;;
  ps) [[ $2 == -aq ]] || exit 64; need_filter "$@"; of containers ;;
  inspect) [[ $3 == *com.docker.compose.project.working_dir* ]] || exit 64; sed -n 2p $d/containers/$4 ;;
  stop) exit 0 ;;
  rm) shift; for a in "$@"; do [[ $a == -* ]] || rm -f $d/containers/$a; done ;;
  network)
    case $2 in
      ls) need_filter "$@"; of networks ;;
      rm) shift 2; for a in "$@"; do rm -f $d/networks/$a; done ;;
      *) exit 64 ;;
    esac ;;
  volume)
    case $2 in
      ls) need_filter "$@"; of volumes ;;
      rm) [[ -e $d/sticky ]] && { print -u2 "Error response from daemon: volume is in use"; exit 1 }
          shift 2; for a in "$@"; do rm -f $d/volumes/$a; done ;;
      *) exit 64 ;;
    esac ;;
  *) print -u2 "fake docker: unexpected $*"; exit 64 ;;
esac
EOF
chmod +x $root/bin/gh $root/bin/docker

# ---- fixture ----------------------------------------------------------------------------
g() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 command git -c user.name=t -c user.email=t@example.com "$@" }

fixture() {  # <test name>: a repo on main with one commit, an empty registry, docker "default" up
  cur=$1 out='' rc=0 TIDY_CWD='' TIDY_ENV=''
  T=$root/$1 st=$root/$1/state repo=$root/$1/dev/proj reg=$root/$1/home/.claude/worktree-registry.json
  mkdir -p $T/home/.claude $st/gh/pr $st/docker/default $T/dev
  touch $st/docker/default/up $st/docker.log $st/gh.log
  print main > $st/gh/default-branch
  print '{"worktrees": []}' > $reg
  g init -q -b main $repo
  print -l .env.local .dev-stack.json .local-storage/ node_modules/ .claude/ > $repo/.gitignore
  print hello > $repo/README.md
  g -C $repo add -A && g -C $repo commit -q -m init
}

lane() {  # <name> <branch> [sibling|claude]: a worktree with one commit. Sets wt and head.
  [[ ${3:-sibling} == sibling ]] && wt=$repo-worktrees/$1 || wt=$repo/.claude/worktrees/$1
  mkdir -p ${wt:h}
  g -C $repo worktree add -q -b $2 $wt
  print "work on $1" > $wt/$1.txt
  g -C $wt add -A && g -C $wt commit -q -m "work on $1"
  head=$(g -C $wt rev-parse HEAD)
}

resources() {  # <daemon> <project> <working dir>: one container, network and volume there
  local d=$st/docker/$1
  mkdir -p $d/containers $d/networks $d/volumes; touch $d/up
  print -l $2 $3 > $d/containers/c-$2
  print $2 > $d/networks/n-$2
  print $2 > $d/volumes/${2}_pgdata
}

stack() {  # <tree> <project> <runtime> [daemon]: state file, .env.local and the stack itself
  cat > $1/.dev-stack.json <<EOF
{
  "branch": "first-branch",
  "composeProjectName": "$2",
  "postgresPort": 5550,
  "storageLocalRoot": "$1/.local-storage",
  "dockerRuntime": "$3",
  "worktreePath": "$1"
}
EOF
  print -l 'ADMIN_OWNER_DISPLAY_NAME=Primary Admin' "COMPOSE_PROJECT_NAME=$2" > $1/.env.local
  resources ${4:-$3} $2 $1/infra/docker
}

pr() {  # <branch> <STATE> <head sha> [base] [number]
  jq -n --arg s $2 --arg h $3 --arg b ${4:-main} --argjson n ${5:-101} '[{
      number: $n, state: $s, headRefOid: $h, baseRefName: $b,
      mergedAt: (if $s == "MERGED" then "2026-11-25T00:40:00Z" else null end),
      closedAt: (if $s == "OPEN" then null else "2026-11-25T00:41:00Z" end)}]' \
    > $st/gh/pr/${1//\//_}.json
}

row() {  # <tree> <branch> <status> [notes]
  local tmp
  tmp=$(jq --arg rp $repo --arg w $1 --arg b $2 --arg s $3 --arg n "${4:-Adopted 2026-11-20; dev stack on 5550}" \
    '.worktrees += [{repo: "proj", repo_path: $rp, plan: ($w | split("/") | last), worktree_path: $w,
        branch: $b, created: "2026-11-20", status: $s, port_offset: 100, notes: $n}]' $reg) \
    && print -r -- $tmp > $reg
}

# A lane that passes every check: merged PR at its head, registry row merged, stack on colima.
good() {  # <name> <branch>
  lane $1 $2
  stack $wt music-platform-$1 colima
  pr $2 MERGED $head
  row $wt $2 merged
}

tidy() {  # [args]: runs lane-tidy from $TIDY_CWD (default: the temp dir) with $TIDY_ENV added
  out=$(cd ${TIDY_CWD:-$T} && env HOME=$T/home FAKE_STATE=$st PATH=$root/bin:$PATH ${=TIDY_ENV} zsh $script "$@" 2>&1)
  rc=$?
}

# ---- assertions -------------------------------------------------------------------------
pass=0 fail=0
check() {  # <what> <command...>
  local what=$1; shift
  if "$@"; then (( pass++ )); return 0; fi
  (( fail++ ))
  print -r -- "FAIL [$cur] $what"
  [[ -n $out ]] && print -r -- "$out" | sed 's/^/      | /'
  return 0
}
has() { [[ $out == *"$1"* ]] }
hasnt() { [[ $out != *"$1"* ]] }
exists() { [[ -e $1 ]] }
gone() { [[ ! -e $1 && ! -L $1 ]] }
is() { [[ $1 == $2 ]] }
has_branch() { g -C $repo rev-parse -q --verify refs/heads/$1 >/dev/null }
no_branch() { ! has_branch $1 }
dlog() { grep -E -q -e "$1" $st/docker.log }
no_dlog() { ! grep -E -q -e "$1" $st/docker.log }
no_docker_writes() { no_dlog '(^| )(stop|rm) ' }
regq() { jq -r "$1" $reg }
kept() {  # <tree> <branch>: nothing was removed
  check "tree is still there" exists $1/.git
  check "branch $2 is still there" has_branch $2
}

typeset -a tests
T_() { tests+=($1) }

# ---- tests: the lane it takes ------------------------------------------------------------
T_ dry_run_changes_nothing; dry_run_changes_nothing() {
  good feat-a feat/a
  local before=$(<$reg)
  tidy --dry-run $repo
  check "exit 0" is $rc 0
  check "says what it would do" has "would   feat-a"
  check "names the stack" has "music-platform-feat-a"
  kept $wt feat/a
  check "registry untouched" is "$(<$reg)" "$before"
  check "no docker removal" no_docker_writes
  check "container still there" exists $st/docker/colima/containers/c-music-platform-feat-a
}

T_ tidies_a_merged_lane; tidies_a_merged_lane() {
  good feat-a feat/a
  resources colima other-project /somewhere/else
  resources default music-platform-feat-a $wt/infra/docker
  local tmp; tmp=$(jq '.worktrees += [{repo: "else", repo_path: "/nowhere", worktree_path: "/nowhere-worktrees/x", branch: "b", status: "merged", port_offset: 300, notes: "n"}]' $reg) && print -r -- $tmp > $reg
  tidy $repo
  check "exit 0" is $rc 0
  check "reports done" has "done    feat-a"
  check "tree removed" gone $wt
  check "branch deleted" no_branch feat/a
  check "container removed" gone $st/docker/colima/containers/c-music-platform-feat-a
  check "network removed" gone $st/docker/colima/networks/n-music-platform-feat-a
  check "volume removed" gone $st/docker/colima/volumes/music-platform-feat-a_pgdata
  check "another project's volume kept" exists $st/docker/colima/volumes/other-project_pgdata
  check "same name in another daemon kept" exists $st/docker/default/volumes/music-platform-feat-a_pgdata
  check "targets the colima socket" dlog "^-H unix://$T/home/.colima/default/docker.sock ps -aq"
  check "never runs compose" no_dlog ' compose '
  check "row stays merged" is "$(regq '.worktrees[0].status')" merged
  check "port offset cleared" is "$(regq '.worktrees[0].port_offset')" null
  check "merged_at is GitHub's" is "$(regq '.worktrees[0].merged_at')" 2026-11-25T00:40:00Z
  check "note appended" is "$(regq '.worktrees[0].notes | startswith("Adopted 2026-11-20; dev stack on 5550 | lane-tidy: PR #101 merged; stack music-platform-feat-a on colima torn down; tree removed; branch feat/a deleted.")')" true
  check "other repo's row untouched" is "$(regq '.worktrees[1] | tojson')" '{"repo":"else","repo_path":"/nowhere","worktree_path":"/nowhere-worktrees/x","branch":"b","status":"merged","port_offset":300,"notes":"n"}'
  check "main checkout intact" exists $repo/README.md
}

T_ keeps_an_existing_merged_at; keeps_an_existing_merged_at() {
  good feat-a feat/a
  local tmp; tmp=$(jq '.worktrees[0].merged_at = "2026-11-24"' $reg) && print -r -- $tmp > $reg
  tidy $repo
  check "tree removed" gone $wt
  check "merged_at kept" is "$(regq '.worktrees[0].merged_at')" 2026-11-24
}

T_ stack_already_gone; stack_already_gone() {
  good feat-a feat/a
  rm -r $st/docker/colima/containers $st/docker/colima/networks $st/docker/colima/volumes
  tidy $repo
  check "says the stack is gone" has "already gone"
  check "tree removed" gone $wt
  check "branch deleted" no_branch feat/a
}

T_ named_docker_context; named_docker_context() {
  lane feat-a feat/a; stack $wt music-platform-feat-a desktop-linux
  pr feat/a MERGED $head; row $wt feat/a merged
  tidy $repo
  check "uses the context" dlog '^--context desktop-linux ps -aq'
  check "volume removed" gone $st/docker/desktop-linux/volumes/music-platform-feat-a_pgdata
  check "tree removed" gone $wt
}

T_ lane_under_claude_worktrees; lane_under_claude_worktrees() {
  lane feat-a feat/a claude; stack $wt music-platform-feat-a colima
  pr feat/a MERGED $head; row $wt feat/a merged "Adopted 2026-12-01; background-session tree"
  tidy $repo
  check "tree removed" gone $wt
  check "branch deleted" no_branch feat/a
}

T_ lane_filter; lane_filter() {
  good feat-a feat/a; local a=$wt
  good feat-b feat/b; local b=$wt
  tidy --lane feat-a $repo
  check "named lane removed" gone $a
  check "other lane kept" exists $b/.git
  check "other lane not mentioned" hasnt feat-b
  tidy --lane nope $repo
  check "unknown lane is reported" has "nope"
  check "other lane still kept" exists $b/.git
}

T_ default_repo_is_cwd; default_repo_is_cwd() {
  good feat-a feat/a
  TIDY_CWD=$repo; tidy
  check "exit 0" is $rc 0
  check "tree removed" gone $wt
}

T_ history_rows_same_tree; history_rows_same_tree() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima; pr feat/a MERGED $head
  row $wt feat/a merged "first PR from this branch"
  row $wt feat/a merged "second PR from this branch"
  row $wt feat/old merged "another lane that used the same folder"
  tidy $repo
  check "tree removed" gone $wt
  check "earlier row untouched" is "$(regq '.worktrees[0].notes')" "first PR from this branch"
  check "last row for this branch closed" is "$(regq '.worktrees[1].port_offset')" null
  check "other branch's row untouched" is "$(regq '.worktrees[2].notes')" "another lane that used the same folder"
}

# Another session adds a row while lane-tidy is at work, which shifts every index.
T_ registry_changes_underneath; registry_changes_underneath() {
  good feat-a feat/a
  print -r -- 'if [[ "$*" == *"volume rm"* ]]; then
  tmp=$(jq --arg rp "$HOOK_REPO" '"'"'.worktrees = [{repo: "proj", repo_path: $rp, worktree_path: ($rp + "-worktrees/new"),
      branch: "feat/new", status: "active", port_offset: 200, notes: "started while lane-tidy ran"}] + .worktrees'"'"' $HOME/.claude/worktree-registry.json) \
    && print -r -- $tmp > $HOME/.claude/worktree-registry.json
fi' > $st/docker-hook
  TIDY_ENV="HOOK_REPO=$repo"; tidy $repo
  check "tree removed" gone $wt
  check "no warning" hasnt "warn"
  check "the new row is untouched" is "$(regq '.worktrees[0] | [.status, (.port_offset | tostring), .notes] | join("/")')" "active/200/started while lane-tidy ran"
  check "the lane's row is closed" is "$(regq '.worktrees[1].port_offset')" null
  check "the lane's row is noted" is "$(regq '.worktrees[1].notes | contains("lane-tidy: PR #101 merged")')" true
}

T_ media_root_outside_tree; media_root_outside_tree() {
  good feat-a feat/a
  local tmp; tmp=$(jq --arg p $T/media '.storageLocalRoot = $p' $wt/.dev-stack.json) && print -r -- $tmp > $wt/.dev-stack.json
  mkdir -p $T/media
  tidy $repo
  check "tree removed" gone $wt
  check "says the media root was left" has "$T/media"
  check "media root still there" exists $T/media
}

# ---- tests: branches it must not delete unasked -------------------------------------------
T_ abandoned_keeps_branch; abandoned_keeps_branch() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima
  pr feat/a CLOSED $head; row $wt feat/a abandoned
  tidy $repo
  check "exit 0" is $rc 0
  check "tree removed" gone $wt
  check "branch kept" has_branch feat/a
  check "says why" has "closed unmerged"
  check "volume removed" gone $st/docker/colima/volumes/music-platform-feat-a_pgdata
  check "row stays abandoned" is "$(regq '.worktrees[0].status')" abandoned
  check "abandoned_at set" is "$(regq '.worktrees[0].abandoned_at')" 2026-11-25T00:41:00Z
}

T_ abandoned_with_flag; abandoned_with_flag() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima
  pr feat/a CLOSED $head; row $wt feat/a abandoned
  tidy --delete-unmerged $repo
  check "tree removed" gone $wt
  check "branch deleted" no_branch feat/a
}

T_ merged_into_another_base; merged_into_another_base() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima
  pr feat/a MERGED $head feat/parent; row $wt feat/a merged
  tidy $repo
  check "tree removed" gone $wt
  check "branch kept" has_branch feat/a
  check "says why" has "merged into feat/parent"
}

T_ registry_merged_but_closed; registry_merged_but_closed() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima
  pr feat/a CLOSED $head; row $wt feat/a merged
  tidy --delete-unmerged $repo
  check "says so" has "closed unmerged"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

# ---- tests: lanes that aren't done --------------------------------------------------------
T_ open_pr; open_pr() {
  good feat-a feat/a; pr feat/a OPEN $head
  tidy $repo
  check "says open" has "PR #101 is open"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ no_pr; no_pr() {
  good feat-a feat/a; rm $st/gh/pr/feat_a.json
  tidy $repo
  check "says no PR" has "no PR for feat/a"
  kept $wt feat/a
}

T_ gh_fails_for_a_lane; gh_fails_for_a_lane() {
  good feat-a feat/a; touch $st/gh/fail-pr
  tidy $repo
  check "says gh failed" has "gh couldn't look up feat/a"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ active_row_not_taken; active_row_not_taken() {
  lane feat-a feat/a; stack $wt music-platform-feat-a colima
  pr feat/a MERGED $head; row $wt feat/a active
  tidy $repo
  check "exit 0" is $rc 0
  kept $wt feat/a
  check "no done line" hasnt "done    "
}

T_ active_row_beside_merged; active_row_beside_merged() {
  good feat-a feat/a; row $wt feat/a active "reused for a new PR"
  tidy $repo
  check "says active" has "active"
  kept $wt feat/a
}

T_ autopilot_row; autopilot_row() {
  lane agent-1 worktree-agent-1 claude; stack $wt music-platform-agent-1 colima
  pr worktree-agent-1 MERGED $head; row $wt worktree-agent-1 merged "autopilot: #991"
  tidy $repo
  check "points at autopilot" has "autopilot --tidy"
  kept $wt worktree-agent-1
  check "no docker call" is "$(<$st/docker.log)" ""
}

T_ different_branch_than_rows; different_branch_than_rows() {
  good feat-a feat/a
  g -C $wt checkout -q -b feat/next
  tidy $repo
  check "says the branch" has "feat/next"
  kept $wt feat/a
}

T_ no_candidates; no_candidates() {
  tidy $repo
  check "exit 0" is $rc 0
  check "says nothing to do" has "no merged or abandoned lanes"
}

# ---- tests: unpushed or uncommitted work ---------------------------------------------------
T_ dirty_tree; dirty_tree() {
  good feat-a feat/a; print junk > $wt/junk.txt
  tidy $repo
  check "says uncommitted" has "uncommitted"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ modified_file; modified_file() {
  good feat-a feat/a; print more >> $wt/feat-a.txt
  tidy $repo
  check "says uncommitted" has "uncommitted"
  kept $wt feat/a
}

T_ head_past_the_pr; head_past_the_pr() {
  good feat-a feat/a
  print extra > $wt/extra.txt; g -C $wt add -A; g -C $wt commit -q -m "after the PR"
  tidy $repo
  check "says HEAD differs" has "isn't PR #101's last head"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

# ---- tests: a tree git would refuse to remove, caught before the stack goes ----------------
T_ locked_worktree; locked_worktree() {
  good feat-a feat/a
  g -C $repo worktree lock $wt
  tidy $repo
  check "says locked" has "locked"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

# ---- tests: the stack ---------------------------------------------------------------------
T_ no_state_file; no_state_file() {
  good feat-a feat/a; rm $wt/.dev-stack.json
  tidy $repo
  check "exit 0" is $rc 0
  check "says keep" has "keep    feat-a"
  check "says why" has "no .dev-stack.json"
  check "names the .env.local project" has "music-platform-feat-a"
  kept $wt feat/a
  check "no docker call" is "$(<$st/docker.log)" ""
  check "row untouched" is "$(regq '.worktrees[0].port_offset')" 100
}

T_ no_stack_files_at_all; no_stack_files_at_all() {
  lane feat-a feat/a; pr feat/a MERGED $head; row $wt feat/a merged
  tidy $repo
  check "says why" has "no .dev-stack.json"
  kept $wt feat/a
}

T_ state_file_is_a_symlink; state_file_is_a_symlink() {
  good feat-a feat/a
  mv $wt/.dev-stack.json $T/elsewhere.json; ln -s $T/elsewhere.json $wt/.dev-stack.json
  tidy $repo
  check "says so" has "isn't a plain file"
  kept $wt feat/a
}

T_ state_file_unparseable; state_file_unparseable() {
  good feat-a feat/a; print '{not json' > $wt/.dev-stack.json
  tidy $repo
  check "says so" has "can't parse"
  kept $wt feat/a
}

T_ bad_project_name; bad_project_name() {
  good feat-a feat/a
  local tmp; tmp=$(jq '.composeProjectName = "--all"' $wt/.dev-stack.json) && print -r -- $tmp > $wt/.dev-stack.json
  print 'COMPOSE_PROJECT_NAME=--all' > $wt/.env.local
  tidy $repo
  check "says so" has "isn't a compose project name"
  kept $wt feat/a
  check "no docker call" is "$(<$st/docker.log)" ""
}

T_ state_file_for_another_tree; state_file_for_another_tree() {
  good feat-a feat/a
  local tmp; tmp=$(jq --arg p $repo '.worktreePath = $p' $wt/.dev-stack.json) && print -r -- $tmp > $wt/.dev-stack.json
  tidy $repo
  check "says so" has "was written for"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ env_names_another_project; env_names_another_project() {
  good feat-a feat/a; print 'COMPOSE_PROJECT_NAME=music-platform-feat-z' >> $wt/.env.local
  tidy $repo
  check "names both" has "music-platform-feat-z"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ project_named_by_main_checkout; project_named_by_main_checkout() {
  good feat-a feat/a; print 'COMPOSE_PROJECT_NAME=music-platform-feat-a' > $repo/.env.local
  tidy $repo
  check "says so" has "also named by"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ project_named_by_another_lane; project_named_by_another_lane() {
  good feat-a feat/a; local a=$wt
  lane feat-b feat/b
  print '{"composeProjectName": "music-platform-feat-a"}' > $wt/.dev-stack.json
  tidy $repo
  check "says so" has "also named by"
  kept $a feat/a
}

T_ container_from_elsewhere; container_from_elsewhere() {
  good feat-a feat/a
  print -l music-platform-feat-a $repo/infra/docker > $st/docker/colima/containers/c-music-platform-feat-a
  tidy $repo
  check "says so" has "started from"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ daemon_unreachable; daemon_unreachable() {
  good feat-a feat/a; rm $st/docker/colima/up
  tidy $repo
  check "says so" has "isn't reachable"
  kept $wt feat/a
}

T_ custom_docker_host; custom_docker_host() {
  lane feat-a feat/a; stack $wt music-platform-feat-a custom:tcp://10.0.0.9:2375 default
  pr feat/a MERGED $head; row $wt feat/a merged
  tidy $repo
  check "says so" has "custom docker host"
  kept $wt feat/a
  check "no docker call" is "$(<$st/docker.log)" ""
}

T_ unknown_docker_context; unknown_docker_context() {
  lane feat-a feat/a; stack $wt music-platform-feat-a ghost default
  pr feat/a MERGED $head; row $wt feat/a merged
  tidy $repo
  check "says so" has "no docker context named 'ghost'"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

T_ teardown_incomplete; teardown_incomplete() {
  good feat-a feat/a; touch $st/docker/colima/sticky
  tidy $repo
  check "exit 1" is $rc 1
  check "says what is left" has "still has"
  kept $wt feat/a
  check "row untouched" is "$(regq '.worktrees[0].port_offset')" 100
}

T_ docker_host_env_ignored; docker_host_env_ignored() {
  good feat-a feat/a
  TIDY_ENV='DOCKER_HOST=tcp://10.0.0.9:2375 DOCKER_CONTEXT=other'; tidy $repo
  check "exit 0" is $rc 0
  check "tree removed" gone $wt
}

# ---- tests: trees it must never touch -----------------------------------------------------
T_ main_checkout_row; main_checkout_row() {
  print '{"composeProjectName": "music-platform-main", "dockerRuntime": "colima", "worktreePath": "'$repo'"}' > $repo/.dev-stack.json
  print 'COMPOSE_PROJECT_NAME=music-platform-main' > $repo/.env.local
  resources colima music-platform-main $repo/infra/docker
  pr main MERGED $(g -C $repo rev-parse HEAD); row $repo main merged "No worktree -- main checkout, short-lived branches"
  tidy $repo
  check "says main checkout" has "main checkout"
  check "main checkout intact" exists $repo/.git/HEAD
  check "main branch intact" has_branch main
  check "no docker call" is "$(<$st/docker.log)" ""
  check "its volume intact" exists $st/docker/colima/volumes/music-platform-main_pgdata
}

T_ plain_folder_under_worktrees; plain_folder_under_worktrees() {
  mkdir -p $repo-worktrees/fake; print x > $repo-worktrees/fake/file
  row $repo-worktrees/fake feat/fake merged
  tidy $repo
  check "says so" has "not a worktree of"
  check "folder intact" exists $repo-worktrees/fake/file
}

T_ worktree_somewhere_else; worktree_somewhere_else() {
  mkdir -p $T/other
  g -C $repo worktree add -q -b feat/far $T/other/far
  pr feat/far MERGED $(g -C $T/other/far rev-parse HEAD); row $T/other/far feat/far merged
  tidy $repo
  check "says so" has "not directly under"
  check "tree intact" exists $T/other/far/.git
}

T_ another_repos_checkout; another_repos_checkout() {
  g init -q -b main $repo-worktrees/impostor
  g -C $repo-worktrees/impostor commit -q --allow-empty -m x
  row $repo-worktrees/impostor main merged
  tidy $repo
  check "says so" has "not a worktree of"
  check "it's intact" exists $repo-worktrees/impostor/.git/HEAD
}

T_ planted_config_worktree; planted_config_worktree() {
  good feat-a feat/a
  print -l '[core]' "	fsmonitor = touch $T/pwned" > $repo/.git/worktrees/feat-a/config.worktree
  tidy $repo
  check "says so" has "nonstandard git metadata"
  kept $wt feat/a
  check "nothing ran" gone $T/pwned
}

T_ planted_commondir; planted_commondir() {
  good feat-a feat/a
  mkdir -p $T/evil; print -l '[core]' "	fsmonitor = touch $T/pwned" > $T/evil/config
  print $T/evil > $repo/.git/worktrees/feat-a/commondir
  tidy $repo
  check "says so" has "nonstandard git metadata"
  check "tree intact" exists $wt/.git
  check "nothing ran" gone $T/pwned
}

T_ git_file_points_elsewhere; git_file_points_elsewhere() {
  good feat-a feat/a
  print "gitdir: $T/evil" > $wt/.git
  tidy $repo
  check "says so" has "doesn't point at"
  check "tree intact" exists $wt/feat-a.txt
}

T_ repo_config_outside_allowlist; repo_config_outside_allowlist() {
  good feat-a feat/a
  g -C $repo config core.fsmonitor "touch $T/pwned"
  tidy $repo
  check "nonzero exit" is $rc 1
  check "names the key" has "core.fsmonitor"
  check "tree intact" exists $wt/.git
  check "nothing ran" gone $T/pwned
  check "no docker call" is "$(<$st/docker.log)" ""
}

T_ shell_inside_the_lane; shell_inside_the_lane() {
  good feat-a feat/a
  TIDY_CWD=$wt; tidy $repo
  check "says so" has "your shell is inside it"
  kept $wt feat/a
  check "no docker removal" no_docker_writes
}

# ---- tests: the command line --------------------------------------------------------------
T_ repo_arg_is_a_lane; repo_arg_is_a_lane() {
  good feat-a feat/a
  tidy $wt
  check "nonzero exit" is $rc 1
  check "points at the main checkout" has "$repo"
  kept $wt feat/a
}

T_ not_a_checkout; not_a_checkout() {
  mkdir -p $T/plain
  tidy $T/plain
  check "nonzero exit" is $rc 1
  check "says so" has "not inside a git checkout"
}

T_ unknown_option; unknown_option() {
  good feat-a feat/a
  tidy --force $repo
  check "nonzero exit" is $rc 1
  check "says so" has "unknown option --force"
  kept $wt feat/a
}

T_ help; help() {
  tidy --help
  check "exit 0" is $rc 0
  check "prints usage" has "--dry-run"
}

T_ gh_cannot_reach_github; gh_cannot_reach_github() {
  good feat-a feat/a; touch $st/gh/fail
  tidy $repo
  check "tree intact" exists $wt/.git
  check "no docker removal" no_docker_writes
  check "no done line" hasnt "done    "
}

T_ registry_missing; registry_missing() {
  rm $reg
  tidy $repo
  check "nonzero exit" is $rc 1
  check "says so" has "no registry"
}

# ---- tests: the script itself -------------------------------------------------------------
# The git helpers are a copy of autopilot's. They must stay the same code, apart from the
# name in their messages, or "the same safety checks" stops being true.
T_ helpers_match_autopilot; helpers_match_autopilot() {
  local ap=${script:h}/autopilot
  block() { awk '/^# ---- git a sandboxed session/ { on = 1; print; next } on && /^# ---- / { exit } on' $1 }
  check "autopilot is beside the script" exists $ap
  block $ap > $T/autopilot.block
  block $script | sed 's/lane-tidy:/autopilot:/' > $T/lane-tidy.block
  check "block holds the three helpers" is "$(grep -c -E '^(sgit|find_git|git_config_ok)\(\) \{$' $T/lane-tidy.block)" 3
  out=$(diff $T/autopilot.block $T/lane-tidy.block 2>&1)
  check "blocks are identical" is $? 0
}

T_ no_decorative_unicode; no_decorative_unicode() {
  out=$(LC_ALL=C grep -n '[^[:print:][:space:]]' $script)
  check "script is plain ASCII" is "$out" ""
}

# ---- run ----------------------------------------------------------------------------------
[[ -r $script ]] || { print -r -- "no script at $script"; exit 1 }
for t in $tests; do
  [[ -z ${ONLY:-} || $ONLY == $t ]] || continue
  fixture $t
  $t
done
print -r -- "$pass passed, $fail failed"
(( fail == 0 ))
