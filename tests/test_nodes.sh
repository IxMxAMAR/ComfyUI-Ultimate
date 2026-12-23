#!/usr/bin/env bash
# shellcheck source=helpers.sh
. "$(dirname "$0")/helpers.sh"
. "$(dirname "$0")/../scripts/node_manifest.sh"

new_node_sandbox() {
  new_sandbox
  export COMFY_NODES_DIR="$SANDBOX/custom_nodes"
  export CN_BAKED_LIST="$SANDBOX/expected_packs.txt"
  mkdir -p "$COMFY_NODES_DIR"
  printf 'ComfyUI-Manager\nrgthree-comfy\n' > "$CN_BAKED_LIST"
}

# Builds a fake installed node that looks like a real git checkout.
fake_node_repo() {
  local name="$1" url="$2"
  local d="$COMFY_NODES_DIR/$name"
  mkdir -p "$d"
  git -C "$d" init -q 2>/dev/null
  git -C "$d" config user.email t@t.t; git -C "$d" config user.name t
  git -C "$d" remote add origin "$url" 2>/dev/null
  echo x > "$d/f.txt"; git -C "$d" add -A; git -C "$d" commit -qm x
  git -C "$d" rev-parse HEAD
}

echo "-- cn_dirname_from_url"
new_node_sandbox
assert_eq "$(cn_dirname_from_url https://github.com/foo/Bar-Nodes.git)" "Bar-Nodes" "strips .git"
assert_eq "$(cn_dirname_from_url https://github.com/foo/Bar-Nodes)"     "Bar-Nodes" "handles no .git"
assert_eq "$(cn_dirname_from_url https://github.com/foo/Bar-Nodes/)"    "Bar-Nodes" "handles trailing slash"
cleanup_sandbox

echo "-- cn_parse normalises the manifest"
new_node_sandbox
cat > "$WORKSPACE/comfy_nodes.txt" <<'EOF'
# a comment

MyNode https://github.com/foo/MyNode.git abc123
OtherNode https://github.com/foo/OtherNode.git
https://github.com/foo/Shorthand.git
EOF
out="$(cn_parse "$WORKSPACE/comfy_nodes.txt")"
assert_eq "$(echo "$out" | wc -l | tr -d ' ')" "3" "comments and blanks are skipped"
assert_eq "$(echo "$out" | sed -n 1p)" "MyNode https://github.com/foo/MyNode.git abc123" "three-field line kept as-is"
assert_eq "$(echo "$out" | sed -n 2p)" "OtherNode https://github.com/foo/OtherNode.git HEAD" "missing sha defaults to HEAD"
assert_eq "$(echo "$out" | sed -n 3p)" "Shorthand https://github.com/foo/Shorthand.git HEAD" "bare url infers the dirname"
cleanup_sandbox

echo "-- cn_is_baked protects the image's own node packs"
new_node_sandbox
assert_true  "a baked pack is recognised"     cn_is_baked ComfyUI-Manager
assert_true  "another baked pack"             cn_is_baked rgthree-comfy
assert_true  "a user node is not baked" bash -c '. "'"$(dirname "$0")"'/../scripts/node_manifest.sh"; ! cn_is_baked MyRandomNode'
cleanup_sandbox

echo "-- cn_freeze_lines captures user nodes only, at their exact commit"
new_node_sandbox
sha_user="$(fake_node_repo MyNode https://github.com/foo/MyNode.git)"
fake_node_repo ComfyUI-Manager https://github.com/ltdrdata/ComfyUI-Manager.git >/dev/null
mkdir -p "$COMFY_NODES_DIR/not-a-repo"
out="$(cn_freeze_lines)"
assert_eq "$(echo "$out" | wc -l | tr -d ' ')" "1" "only the non-baked git checkout is captured"
assert_eq "$out" "MyNode https://github.com/foo/MyNode.git $sha_user" "captured with url and exact sha"
cleanup_sandbox

echo "-- registry-installed packs (no .git) are still recordable"
new_node_sandbox
# ComfyUI-Manager installs from the Comfy Registry as an archive, so there is no
# .git directory — but the Registry mandates a Repository url in pyproject.toml.
mkdir -p "$COMFY_NODES_DIR/RegistryNode"
cat > "$COMFY_NODES_DIR/RegistryNode/pyproject.toml" <<'EOF'
[project]
name = "RegistryNode"
version = "0.4.30"

[project.urls]
Repository = "https://github.com/someone/RegistryNode"
EOF
assert_eq "$(cn_repo_url_from_pyproject "$COMFY_NODES_DIR/RegistryNode")" \
  "https://github.com/someone/RegistryNode" "repository url is read from pyproject"
out="$(cn_freeze_lines)"
assert_eq "$out" "RegistryNode https://github.com/someone/RegistryNode HEAD" \
  "a non-git pack is recorded from its pyproject, tracking HEAD"
cleanup_sandbox

echo "-- a pack with no git and no pyproject url is reported, not silently dropped"
new_node_sandbox
mkdir -p "$COMFY_NODES_DIR/MysteryNode"
echo "print('hi')" > "$COMFY_NODES_DIR/MysteryNode/__init__.py"
assert_eq "$(cn_freeze_lines)" "" "it is not recorded, because there is nothing to record"
assert_eq "$(cn_unrecordable_dirs)" "MysteryNode" "but it IS reported as unrecordable"
cleanup_sandbox

echo "-- git wins over pyproject when both exist"
new_node_sandbox
sha_g="$(fake_node_repo BothNode https://github.com/foo/BothNode.git)"
cat > "$COMFY_NODES_DIR/BothNode/pyproject.toml" <<'EOF'
[project.urls]
Repository = "https://github.com/wrong/Other"
EOF
assert_eq "$(cn_freeze_lines)" "BothNode https://github.com/foo/BothNode.git $sha_g" \
  "the real checkout's remote and sha win"
cleanup_sandbox

echo "-- a hand-edited manifest: no final newline, CRLF line endings"
new_node_sandbox
printf 'A https://x/A abc\r\nB https://x/B' > "$WORKSPACE/comfy_nodes.txt"
assert_eq "$(cn_parse | tr '\n' '|')" "A https://x/A abc|B https://x/B HEAD|" "last entry kept, CR stripped"
cleanup_sandbox

echo "-- a node that could not be fetched stays in the manifest"
new_node_sandbox
export CN_FAILED_LIST="$SANDBOX/failed"
printf 'Gone https://x/Gone abc\nOther https://x/Other HEAD\n' > "$WORKSPACE/comfy_nodes.txt"
echo Gone > "$CN_FAILED_LIST"
assert_eq "$(cn_failed_lines)" "Gone https://x/Gone abc" "the failed entry is kept, others are not added"
mkdir -p "$COMFY_NODES_DIR/Gone"
assert_eq "$(cn_failed_lines)" "" "once installed it is no longer reported as failed"
unset CN_FAILED_LIST
cleanup_sandbox

echo "-- cn_checkout accepts full and abbreviated commits"
new_node_sandbox
first="$(fake_node_repo Origin https://x/Origin)"
origin="$COMFY_NODES_DIR/Origin"
echo y > "$origin/g.txt"; git -C "$origin" add -A; git -C "$origin" commit -qm y
git -C "$origin" config uploadpack.allowAnySHA1InWant true
git -C "$origin" config uploadpack.allowFilter true
for ref in "$first" "${first:0:12}"; do
  d="$SANDBOX/co-${#ref}"
  git init -q "$d"; git -C "$d" remote add origin "file://$origin"
  cn_checkout "$d" "$ref" >/dev/null 2>&1
  assert_eq "$(git -C "$d" rev-parse HEAD 2>/dev/null)" "$first" "a ${#ref}-character sha is checked out"
done
cleanup_sandbox

echo "-- python's cache folder is not a node"
new_node_sandbox
mkdir -p "$COMFY_NODES_DIR/__pycache__"
assert_eq "$(cn_unrecordable_dirs)" "" "__pycache__ is not reported as unrecordable"
cleanup_sandbox

echo "SUITE_RESULT $TESTS_RUN $TESTS_FAILED $TESTS_SKIPPED"
