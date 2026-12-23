#!/usr/bin/env bash
# Runs the real scripts/restore_nodes.sh and scripts/comfy-nodes against local git
# repositories, with only their /opt paths redirected. No network, no pip: the test
# nodes have no requirements.txt.
cd "$(dirname "$0")" || exit 1
. ./helpers.sh

REPO="$(cd .. && pwd)"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.t
export GIT_CONFIG_NOSYSTEM=1

commit() { # commit <repo> <content> -> sha
  echo "$2" > "$1/node.txt"; git -C "$1" add -A; git -C "$1" commit -qm "$2"; git -C "$1" rev-parse HEAD
}

new_origin() { # new_origin <name>
  git init -q -b main "$SANDBOX/$1"
  git -C "$SANDBOX/$1" config uploadpack.allowAnySHA1InWant true
  git -C "$SANDBOX/$1" config uploadpack.allowFilter true
}

new_restore_sandbox() {
  new_sandbox
  export COMFY_NODES_DIR="$SANDBOX/custom_nodes" CN_BAKED_LIST="$SANDBOX/baked.txt" CN_FAILED_LIST="$SANDBOX/failed"
  export HOME="$SANDBOX"
  mkdir -p "$COMFY_NODES_DIR" "$SANDBOX/scripts"; : > "$CN_BAKED_LIST"
  local f
  for f in restore_nodes.sh node_manifest.sh comfy-nodes; do
    sed -e "s#/opt/scripts#$SANDBOX/scripts#g" -e "s#/opt/constraints.txt#$REPO/constraints.txt#g" \
        -e "s#/tmp/torch.lock#$SANDBOX/torch.lock#g" "$REPO/scripts/$f" > "$SANDBOX/scripts/$f"
  done
  new_origin up; UP="file://$SANDBOX/up"; C1="$(commit "$SANDBOX/up" one)"; C2="$(commit "$SANDBOX/up" two)"
  new_origin fork; FORK="file://$SANDBOX/fork"; F1="$(commit "$SANDBOX/fork" fork)"
  N="$COMFY_NODES_DIR/N"
}

pin()     { printf '%s\n' "$*" > "$WORKSPACE/comfy_nodes.txt"; }
restore() { OUT="$(bash "$SANDBOX/scripts/restore_nodes.sh" 2>&1)"; }
freeze()  { bash "$SANDBOX/scripts/comfy-nodes" freeze >/dev/null 2>&1; }
entry()   { grep -v '^#' "$WORKSPACE/comfy_nodes.txt" | head -1; }
node()    { cat "$N/node.txt" 2>/dev/null; }

t_follow() {
echo "-- install, then follow upstream without losing the user's files"
new_restore_sandbox
pin "N $UP HEAD"; restore
assert_eq "$(node)" "two" "a HEAD entry is installed"
echo mine > "$N/my_settings.json"
commit "$SANDBOX/up" three >/dev/null; restore
assert_eq "$(node)" "three" "it follows upstream"
assert_eq "$(cat "$N/my_settings.json" 2>/dev/null)" "mine" "the user's file survives"
git -C "$SANDBOX/up" reset -q --hard "$C1"; commit "$SANDBOX/up" rewritten >/dev/null; restore
assert_eq "$(node)" "rewritten" "it follows an upstream that rewrote its history"
assert_eq "$(cat "$N/my_settings.json" 2>/dev/null)" "mine" "and still keeps the user's file"
cleanup_sandbox
}

t_edits() {
echo "-- edits to the manifest take effect on an installed node"
new_restore_sandbox
pin "N $UP $C1"; restore
assert_eq "$(node)" "one" "a pinned entry is installed at its commit"
pin "N $UP"; restore
assert_eq "$(node)" "two" "dropping the sha moves to the default branch"
pin "N $UP ${C1:0:12}"; restore
assert_eq "$(node)" "one" "an abbreviated sha moves back"
pin "N $FORK HEAD"; restore
assert_eq "$(node)" "fork" "a new url is followed"
freeze
assert_eq "$(entry)" "N $FORK $F1" "freeze records the new url"
pin "N $UP $C2"; restore
assert_eq "$(node)" "two" "a new url and sha together are followed"
pin "N $UP main"; restore; commit "$SANDBOX/up" three >/dev/null; restore
assert_eq "$(node)" "three" "a branch entry advances"
cleanup_sandbox
}

t_failures() {
echo "-- a failed update or install loses nothing"
new_restore_sandbox
pin "N $UP $C1"; restore
pin "N file://$SANDBOX/nowhere HEAD"; restore
assert_eq "$(node)" "one" "an unreachable new url keeps the installed copy"
freeze
assert_eq "$(entry)" "N $UP $C1" "freeze then records what is really installed"
rm -rf "$N"; pin "N file://$SANDBOX/nowhere HEAD"; restore; freeze
assert_eq "$(entry)" "N file://$SANDBOX/nowhere HEAD" "a node that cannot be fetched stays in the manifest"
assert_eq "$(ls -A "$COMFY_NODES_DIR")" "" "and leaves no half-made folder behind"
cleanup_sandbox
}

t_own_work() {
echo "-- the user's own work is never deleted or moved away"
new_restore_sandbox
git init -q "$N"; echo mine > "$N/node.txt"
pin "N $UP HEAD"; restore
assert_eq "$(node)" "mine" "a folder with files but no commit is left alone"
rm -rf "$N"; restore
commit "$N" "my commit" >/dev/null; commit "$SANDBOX/up" three >/dev/null; restore
assert_eq "$(node)" "my commit" "local commits stay checked out"
git -C "$N" reset -q --hard '@{u}'; echo edited > "$N/node.txt"; commit "$SANDBOX/up" four >/dev/null; restore
assert_eq "$(node)" "edited" "a modified file is not overwritten"
rm -rf "$N"; git init -q "$N"; restore
assert_eq "$(node)" "four" "an interrupted fetch (only .git) is installed again"
cleanup_sandbox
}

# The sections share nothing, so they run side by side.
LOGS="$(mktemp -d)"
SECTIONS="t_follow t_edits t_failures t_own_work"
for t in $SECTIONS; do
  ( "$t"; echo "COUNTS $TESTS_RUN $TESTS_FAILED $TESTS_SKIPPED" ) > "$LOGS/$t" 2>&1 &
done
wait
for t in $SECTIONS; do
  grep -v '^COUNTS' "$LOGS/$t"
  # A section that died has no COUNTS line; count it as a failure.
  read -r _ run failed skipped <<< "$(grep '^COUNTS' "$LOGS/$t" || echo "COUNTS 0 1 0")"
  TESTS_RUN=$((TESTS_RUN + run)); TESTS_FAILED=$((TESTS_FAILED + failed)); TESTS_SKIPPED=$((TESTS_SKIPPED + skipped))
done
rm -rf "$LOGS"

echo "SUITE_RESULT $TESTS_RUN $TESTS_FAILED $TESTS_SKIPPED"
