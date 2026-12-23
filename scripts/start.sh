#!/usr/bin/env bash
# RunPod Pod entrypoint: wire the network volume, start SSH + JupyterLab +
# filebrowser, then run ComfyUI in the foreground.
set -u
export PATH="/opt/venv/bin:$PATH"

WORKSPACE="${WORKSPACE:-/workspace}"
echo "[start] wiring persistent dirs onto $WORKSPACE"
for d in models output input user; do
  mkdir -p "$WORKSPACE/$d"
  if [ -d "/ComfyUI/$d" ] && [ ! -L "/ComfyUI/$d" ]; then
    cp -an "/ComfyUI/$d/." "$WORKSPACE/$d/" 2>/dev/null || true
    rm -rf "/ComfyUI/$d"
  fi
  ln -sfn "$WORKSPACE/$d" "/ComfyUI/$d"
done

# --- SSH (RunPod injects PUBLIC_KEY) ---
if [ -n "${PUBLIC_KEY:-}" ]; then
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  echo "$PUBLIC_KEY" >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
fi
mkdir -p /run/sshd && /usr/sbin/sshd && echo "[start] sshd up on :22" || echo "[start] WARN sshd failed"

# --- JupyterLab (open/no-auth by default; set JUPYTER_TOKEN to require one) ---
JUPYTER_TOKEN="${JUPYTER_TOKEN:-}"
nohup jupyter lab --allow-root --ip=0.0.0.0 --port=8888 --no-browser \
  --ServerApp.token="$JUPYTER_TOKEN" --ServerApp.password='' \
  --ServerApp.root_dir="$WORKSPACE" \
  --ServerApp.allow_origin='*' --ServerApp.allow_remote_access=True \
  --ServerApp.trust_xheaders=True --ServerApp.disable_check_xsrf=True \
  > /var/log/jupyter.log 2>&1 &
if [ -n "$JUPYTER_TOKEN" ]; then
  echo "[start] JupyterLab up on :8888 (token required)"
else
  echo "[start] JupyterLab up on :8888 (no auth)"
fi

# --- filebrowser (noauth, writable db in /tmp) ---
if command -v filebrowser >/dev/null 2>&1; then
  nohup filebrowser -r "$WORKSPACE" -a 0.0.0.0 -p 8080 --noauth -d /tmp/filebrowser.db \
    > /var/log/filebrowser.log 2>&1 &
  echo "[start] filebrowser up on :8080"
else
  echo "[start] filebrowser not installed, skipping :8080"
fi

# --- PodPanel: outputs gallery, downloads, and the drop-in preset runner ---
# Reads the same volume ComfyUI writes to, so the gallery fills up on its own.
# Set PODPANEL_ENABLE=0 to skip it, PODPANEL_TOKEN (read from the environment) to
# require ?token=… .
if [ "${PODPANEL_ENABLE:-1}" = "1" ] && [ -f /opt/scripts/podpanel.py ]; then
  PODPANEL_ARGS="--port ${PODPANEL_PORT:-8090} --output $WORKSPACE/output --workdir $WORKSPACE/model-setup"
  # shellcheck disable=SC2086
  nohup python /opt/scripts/podpanel.py $PODPANEL_ARGS > /var/log/podpanel.log 2>&1 &
  echo "[start] podpanel up on :${PODPANEL_PORT:-8090} (gallery + downloads + preset runner)"
else
  echo "[start] podpanel disabled or missing, skipping :${PODPANEL_PORT:-8090}"
fi

# --- ComfyUI-Manager protection: seed its config & overrides (remaps
#     opencv/onnxruntime, prevents a torch/numpy downgrade). Only __manager: also
#     seeding the legacy user/default/ComfyUI-Manager makes Manager migrate it into
#     another .legacy-manager-backup folder on the volume at every boot. ---
python /opt/scripts/configure_manager.py "$WORKSPACE/user/__manager" \
  || echo "[start] WARN manager configuration reported an error; continuing"

# --- Restore user-pinned custom nodes onto LOCAL disk (see comfy_nodes.txt) ---
# Nodes installed at runtime via ComfyUI-Manager live on the pod's local disk and
# die with the pod. They are restored here from a manifest on the volume rather
# than by symlinking custom_nodes onto it, so node code still imports at local
# NVMe speed. Never fatal: a dead node repo must not stop the pod booting.
bash /opt/scripts/restore_nodes.sh || echo "[start] WARN node restore reported an error; continuing"

# --- OpenCV normalization (a restored node can bring in another variant) ---
if pip list 2>/dev/null | grep -qE '^opencv-(python|python-headless|contrib-python) '; then
  echo "[start] Normalizing OpenCV variants..."
  # Every variant owns the same cv2/ files, so all of them go before the reinstall.
  # Download first: an offline boot must not end up without cv2.
  if pip download -q --no-deps --cache-dir "${PIP_CACHE_DIR:-$WORKSPACE/pip-cache}" -d /tmp/cv2-whl opencv-contrib-python-headless==4.11.0.86 >/dev/null 2>&1; then
    pip uninstall -y opencv-python opencv-python-headless opencv-contrib-python opencv-contrib-python-headless >/dev/null 2>&1
    pip install --no-deps /tmp/cv2-whl/opencv_contrib_python_headless-*.whl >/dev/null 2>&1 \
      || echo "[start] WARN OpenCV reinstall failed"
    rm -rf /tmp/cv2-whl
  else
    echo "[start] WARN could not fetch the OpenCV wheel; keeping the installed cv2"
  fi
fi

# --- comfy-kitchen CUDA gate. Re-applied every boot: updating ComfyUI inside a
#     pod reinstalls comfy-kitchen, which undoes the build-time patch and brings
#     back the MiniMax H3 / convrot VAE decode crash ("detect_k_anchor kernel
#     launch failed: CUDA driver version is insufficient"). Never fatal. ---
if [ -f /opt/scripts/patch_ck_cuda_gate.py ]; then
  python /opt/scripts/patch_ck_cuda_gate.py --report \
    || echo "[start] WARN comfy-kitchen CUDA gate not applied; quantized VAE decode may crash"
fi

# --- ComfyUI (foreground). Attention: prefer the KJNodes 'Patch Sage Attention'
#     node over the global --use-sage-attention flag. ---
cd /ComfyUI
# Do not add --enable-triton-backend here: comfy-kitchen's Triton int8 kernels
# overflow 32-bit offsets on long or high-resolution video (comfy-kitchen #136, #409).
COMFY_ARGS="${COMFY_ARGS:-}"
echo "[start] launching ComfyUI on :8188 (COMFY_ARGS: ${COMFY_ARGS:-none})"
# shellcheck disable=SC2086
exec python main.py --listen 0.0.0.0 --port 8188 ${COMFY_ARGS}
