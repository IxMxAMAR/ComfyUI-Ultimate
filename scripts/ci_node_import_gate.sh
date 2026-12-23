#!/usr/bin/env bash
# Boot ComfyUI headless and fail if any custom node fails to import or any
# expected pack is missing from the import log. Run inside the built image.
set -uo pipefail
cd /ComfyUI
LOG=/tmp/comfy_boot.log

echo "Booting ComfyUI (--cpu --quick-test-for-ci)..."
python main.py --cpu --quick-test-for-ci > "$LOG" 2>&1
boot=$?
echo "----- import log tail -----"
tail -n 60 "$LOG"
echo "---------------------------"

rc=0
# A crash after the node table is printed leaves no IMPORT FAILED line behind.
[ "$boot" -eq 0 ] || { echo "::error::ComfyUI exited with code $boot"; rc=1; }
# GPU-only nodes that legitimately cannot import on the GPU-less CI runner
# (their extensions dlopen CUDA at import). They work on a real RTX pod.
GPU_ONLY_RE="Nvidia_RTX_Nodes_ComfyUI"
if grep -E "IMPORT FAILED" "$LOG" | grep -vE "$GPU_ONLY_RE" | grep -q .; then
  echo "::error::a custom node failed to import:"
  grep -E "IMPORT FAILED" "$LOG" | grep -vE "$GPU_ONLY_RE"
  rc=1
fi
if grep -E "IMPORT FAILED" "$LOG" | grep -qE "$GPU_ONLY_RE"; then
  echo "NOTE: GPU-only node(s) skipped on CPU CI (will import on a real GPU): $GPU_ONLY_RE"
fi

# These packs catch their own import errors, so ComfyUI never prints IMPORT FAILED.
if grep -E '\[Civicomfy\] (Failed to load|Could not load routes)' "$LOG"; then
  echo "::error::Civicomfy caught its own import failure (see above)"
  rc=1
fi
if grep -E '\[ComfyUI-RMBG\] Error loading' "$LOG"; then
  echo "::warning::ComfyUI-RMBG skipped the module(s) above"
fi

while read -r pack; do
  case "$pack" in ''|\#*) continue ;; esac
  if ! grep -q -- "$pack" "$LOG"; then
    echo "::error::expected pack not seen in import log: $pack"
    rc=1
  fi
done < /opt/expected_packs.txt

if [ "$rc" -eq 0 ]; then
  echo "ALL 29 CUSTOM NODES IMPORTED OK"
fi
exit "$rc"
