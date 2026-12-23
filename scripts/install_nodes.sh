#!/usr/bin/env bash
# Clone the 29 custom-node packs at pinned commits and install their deps under
# the global PIP_CONSTRAINT. Every pack is attempted, then any clone, checkout or
# requirements failure fails the build: a pack left at an unpinned commit or without
# a lazily imported dependency would still pass the import gate.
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
      pip install --no-cache-dir nvidia-vfx==0.2.0.0 --extra-index-url https://pypi.nvidia.com/ \
        || { echo "!! nvidia-vfx failed: $name"; fail=1; }
      ;;
    ComfyUI_UltimateSDUpscale)
      # __init__.py downloads the Coyote-A USDU script at IMPORT time if
      # repositories/ultimate_sd_upscale is empty -> fails on any pod network/DNS
      # blip at boot. Vendor it now (network is available in CI) so runtime never
      # needs the network to import. The pack records the script as a submodule.
      git -C "$dest" submodule update --init --depth 1 \
        && [ -f "$dest/repositories/ultimate_sd_upscale/scripts/ultimate-upscale.py" ] \
        && echo "USDU script vendored into image" \
        || { echo "!! USDU vendor failed: $name"; fail=1; }
      install_reqs "$dest"
      ;;
    *)
      install_reqs "$dest"
      ;;
  esac
done < "$PINS"

if [ "$fail" -ne 0 ]; then
  echo "ERROR: a node clone/checkout/requirements step failed (see the !! lines above)."
fi
exit "$fail"
