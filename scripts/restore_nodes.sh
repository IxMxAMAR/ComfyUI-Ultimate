#!/usr/bin/env bash
# Restore the custom nodes listed in /workspace/comfy_nodes.txt onto LOCAL disk,
# then reinstall their Python requirements.
#
# Deliberately NOT `set -e`: a node whose repo has moved, been deleted or gone
# private must never stop the pod from booting. Every failure is logged and
# skipped, and ComfyUI still comes up with everything that did work.

. /opt/scripts/node_manifest.sh

WORKSPACE="${WORKSPACE:-/workspace}"
MANIFEST="$(cn_manifest_path)"
LOG="$(cn_log_path)"

# Ensure virtualenv python/pip are always used and PyTorch cu128 wheel index is available
export PATH="/opt/venv/bin:$PATH"
export VIRTUAL_ENV="/opt/venv"
unset PIP_CONSTRAINT
unset UV_CONSTRAINT
export PIP_NO_CACHE_DIR=0
export PIP_EXTRA_INDEX_URL="${PIP_EXTRA_INDEX_URL:-https://download.pytorch.org/whl/cu128}"

# Wheel cache on the volume, so the second boot is far faster than the first.
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-$WORKSPACE/pip-cache}"
mkdir -p "$PIP_CACHE_DIR"

log() { echo "[nodes] $*" | tee -a "$LOG"; }

if [ ! -f "$MANIFEST" ]; then
  cat > "$MANIFEST" <<'EOF'
# comfy_nodes.txt — custom nodes restored onto this pod at every boot.
#
# The 29 node packs bundled in the image are NOT listed here and must not be;
# they are already installed and load faster than anything restored at runtime.
# This file is only for nodes you add yourself.
#
# Format:  <dirname> <git_url> <commit_sha>
#   - the sha may be omitted to track the default branch
#   - a bare git URL works too; the directory name is inferred
#
# You rarely need to edit this by hand. Install nodes through ComfyUI-Manager as
# usual, then run:   comfy-nodes freeze
# which records everything you have added, at the exact commit you are running.
EOF
  log "created $MANIFEST (no custom nodes pinned yet)"
  exit 0
fi

FAILED_LIST="$(cn_failed_path)"
: > "$FAILED_LIST"

# Hold the torch stack at the image's build: a transitive requirement (xformers
# wants torch>=2.10) would otherwise pull a CUDA-13 torch over cu128.
TORCH_LOCK=/tmp/torch.lock
grep -E '^(torch|torchvision|torchaudio|triton)==' /opt/constraints.txt > "$TORCH_LOCK" 2>/dev/null

count=0; ok=0; failed=0
while read -r name url sha; do
  [ -n "$name" ] || continue
  count=$((count + 1))
  dest="$COMFY_NODES_DIR/$name"

  if cn_is_baked "$name"; then
    log "SKIP $name — already baked into the image (remove it from the manifest)"
    continue
  fi

  if [ -d "$dest/.git" ]; then
    cur="$(git -C "$dest" rev-parse -q --verify HEAD 2>/dev/null)"
    if [ -z "$cur" ] && [ -z "$(find "$dest" -mindepth 1 -maxdepth 1 ! -name .git -print -quit)" ]; then
      rm -rf "$dest"      # an interrupted fetch: only .git, nothing to keep
    else
      # Update in place. The folder can hold the user's own files, so it is never
      # deleted, and a failed update keeps the copy that is already there.
      if [ -z "$cur" ]; then
        log "WARN $name has files but no commit git can read; leaving it as it is"
      elif ! cn_update "$dest" "$url" "$sha" >>"$LOG" 2>&1; then
        log "WARN $name could not be moved to $url ($sha); keeping the installed copy"
      fi
      if [ "$(git -C "$dest" rev-parse -q --verify HEAD 2>/dev/null)" != "$cur" ]; then
        rm -f "$dest/.requirements_installed"
      elif [ -f "$dest/.requirements_installed" ]; then
        log "ok   $name at ${cur:0:12} (requirements satisfied)"
        ok=$((ok + 1))
        continue
      fi
    fi
  fi

  if [ ! -d "$dest" ]; then
    if ! cn_install_new "$dest" "$url" "$sha" >>"$LOG" 2>&1; then
      log "FAIL $name — could not fetch $url ($sha); skipping"
      echo "$name" >> "$FAILED_LIST"
      failed=$((failed + 1))
      continue
    fi
  fi

  if [ -f "$dest/requirements.txt" ]; then
    clean_reqs="/tmp/clean_reqs_${name}.txt"
    if python /opt/scripts/sanitize_requirements.py "$dest/requirements.txt" "$clean_reqs" 2>>"$LOG"; then
      log ">> sanitized requirements for $name"
    else
      cp "$dest/requirements.txt" "$clean_reqs"
    fi

    if [ -s "$clean_reqs" ]; then
      if pip install -c "$TORCH_LOCK" --cache-dir "$PIP_CACHE_DIR" --extra-index-url "$PIP_EXTRA_INDEX_URL" -r "$clean_reqs" >>"$LOG" 2>&1; then
        log "ok   $name installed with requirements"
        touch "$dest/.requirements_installed"
      else
        # Fallback: install line-by-line so one bad package doesn't fail the rest
        log "WARN $name batch reqs failed; attempting per-package fallback..."
        fallback_ok=1
        while read -r req_line; do
          case "$req_line" in ''|\#*) continue ;; esac
          if ! pip install -c "$TORCH_LOCK" --cache-dir "$PIP_CACHE_DIR" --extra-index-url "$PIP_EXTRA_INDEX_URL" "$req_line" >>"$LOG" 2>&1; then
            log "WARN   $name skipped failing requirement: $req_line"
            fallback_ok=0
          fi
        done < "$clean_reqs"
        if [ "$fallback_ok" -eq 1 ]; then
          touch "$dest/.requirements_installed"
        fi
        log "ok   $name installed (per-package fallback completed)"
      fi
      rm -f "$clean_reqs"
    else
      touch "$dest/.requirements_installed"
      log "ok   $name installed (all deps satisfied by base environment)"
    fi
  else
    touch "$dest/.requirements_installed"
    log "ok   $name installed"
  fi
  ok=$((ok + 1))
done <<EOF
$(cn_parse "$MANIFEST")
EOF

log "restored $ok/$count pinned node(s), $failed failed"
exit 0
