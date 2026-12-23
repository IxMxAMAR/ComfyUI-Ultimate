#!/usr/bin/env bash
# Clone the 29 custom-node packs at pinned commits and install their deps under
# the global PIP_CONSTRAINT. The CI import gate (not this script) is the source of
# truth for success, so a single pack's hiccup logs loudly but does not abort the
# build — except clone/checkout failures, which are reported.
set -uo pipefail

PINS="${1:-/opt/node_pins.txt}"
NODES_DIR=/ComfyUI/custom_nodes
mkdir -p "$NODES_DIR"
PIP="uv pip install --no-cache --constraint /opt/constraints.txt"
fail=0

install_reqs () {
  local dir="$1"
  if [ -f "$dir/requirements.txt" ]; then
    echo ">> $PIP -r $dir/requirements.txt"
    $PIP -r "$dir/requirements.txt" || { echo "!! requirements failed: $dir"; fail=1; }
  else
    echo ">> (no requirements.txt) $dir"
  fi
}

while read -r name url sha; do
  case "$name" in ''|\#*) continue ;; esac
  dest="$NODES_DIR/$name"
  echo "==================== $name @ $sha ===================="
  if [ ! -d "$dest/.git" ]; then
    git clone --filter=blob:none "$url" "$dest" || { echo "!! clone failed: $name"; fail=1; continue; }
  fi
  git -C "$dest" checkout -q "$sha" || { echo "!! checkout failed: $name ($sha)"; fail=1; }

  case "$name" in
    ComfyUI-Frame-Interpolation)
      # Never run install.py (it pip-installs torch per-line, clobbering cu128).
      if [ -f "$dest/requirements-no-cupy.txt" ]; then
        $PIP -r "$dest/requirements-no-cupy.txt" || { echo "!! reqs failed: $name"; fail=1; }
      else
        install_reqs "$dest"
      fi
      $PIP cupy-cuda12x || echo "WARN: cupy-cuda12x failed (frame-interp falls back to CPU)"
      ;;
    ComfyUI-Impact-Pack)
      export SAM2_BUILD_CUDA=0      # don't compile a CUDA ext at build time
      install_reqs "$dest"
      ;;
    ComfyUI-RMBG)
      install_reqs "$dest"
      # FeyNoBg imports nobg when the node runs, and upstream made it a manual
      # install. --no-deps skips datasets/pyarrow, which the node never uses.
      $PIP --no-deps "nobg==0.3.2" || { echo "!! nobg failed: $name (FeyNoBg node)"; fail=1; }
      ;;
    Nvidia_RTX_Nodes_ComfyUI)
      # Dep is in pyproject (nvidia-vfx), no requirements.txt -> install explicitly
      # from NVIDIA's index (cp312-abi3 manylinux wheel, ~600MB, bundles TRT/cuDNN).
      pip install --no-cache-dir nvidia-vfx --extra-index-url https://pypi.nvidia.com/ \
        || echo "WARN: nvidia-vfx install failed (RTX VSR node unavailable)"
      ;;
    ComfyUI_UltimateSDUpscale)
      # __init__.py downloads the Coyote-A USDU script at IMPORT time if
      # repositories/ultimate_sd_upscale is empty -> fails on any pod network/DNS
      # blip at boot. Vendor it now (network is available in CI) so runtime never
      # needs the network to import.
      usdu="$dest/repositories/ultimate_sd_upscale"
      rm -rf "$usdu"
      ( git clone --depth 1 https://github.com/Coyote-A/ultimate-upscale-for-automatic1111.git "$usdu" \
        && rm -rf "$usdu/.git" \
        && echo "USDU script vendored into image" ) \
        || { echo "!! USDU vendor failed: $name"; fail=1; }
      install_reqs "$dest"
      ;;
    *)
      install_reqs "$dest"
      ;;
  esac
done < "$PINS"

if [ "$fail" -ne 0 ]; then
  echo "WARNING: a node clone/checkout/requirements step reported a problem. The CI import gate will decide pass/fail."
fi
exit 0
