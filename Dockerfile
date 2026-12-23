# =============================================================================
# ComfyUI-Ultimate — Linux x86_64 / Python 3.12 / CUDA 12.8 / torch cu128
# Blackwell sm_120 (RTX 5090) capable. Software baked; NO model weights.
# =============================================================================
FROM nvidia/cuda:12.8.0-cudnn-devel-ubuntu22.04

# devel base => nvcc + CUDA 12.8 toolchain for the SageAttention source-build
# fallback. Ubuntu 22.04 glibc 2.35 >= 2.28 (manylinux_2_28 cu128 wheels).

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:/usr/local/bin:/usr/bin:/bin \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    MPLBACKEND=Agg \
    HF_HUB_DISABLE_TELEMETRY=1 \
    WAS_BLOCK_AUTO_INSTALL=1

# ---- 1. System deps (python3.12 via deadsnakes) ----
RUN apt-get update && apt-get install -y --no-install-recommends software-properties-common gnupg ca-certificates curl \
 && add-apt-repository -y ppa:deadsnakes/ppa \
 && add-apt-repository -y ppa:ubuntu-toolchain-r/test \
 && apt-get update && apt-get install -y --no-install-recommends \
      python3.12 python3.12-venv python3.12-dev \
      git git-lfs aria2 wget \
      ffmpeg libsndfile1 libglib2.0-0 libgomp1 libgl1 \
      build-essential ninja-build cmake pkg-config libsm6 libxext6 libxrender-dev \
      openssh-server \
 && apt-get install -y --only-upgrade libstdc++6 \
 && { strings /usr/lib/x86_64-linux-gnu/libstdc++.so.6 | grep -q GLIBCXX_3.4.32 \
      && echo "libstdc++ provides GLIBCXX_3.4.32 OK" \
      || { echo "FATAL: GLIBCXX_3.4.32 missing after libstdc++ upgrade"; exit 1; }; } \
 && git lfs install \
 && ssh-keygen -A \
 && sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config \
 && sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config \
 && rm -rf /var/lib/apt/lists/*

# ---- 2. Python 3.12 venv + tooling ----
# constraints.txt applied at build time to ensure a reproducible base image.
COPY constraints.txt /opt/constraints.txt
RUN python3.12 -m venv /opt/venv \
 && python -m pip install --upgrade pip setuptools wheel uv scikit-build-core \
 && mkdir -p /etc && printf "[global]\nextra-index-url = https://download.pytorch.org/whl/cu128\n" > /etc/pip.conf

# ---- 3. torch cu128 FIRST (auto-pulls triton 3.4.0). Assert before building on it. ----
RUN pip install torch==2.8.0+cu128 torchvision==0.23.0+cu128 torchaudio==2.8.0+cu128 \
      --index-url https://download.pytorch.org/whl/cu128 \
 && python -c "import torch; assert torch.version.cuda=='12.8', torch.version.cuda; assert '+cu128' in torch.__version__, torch.__version__; print('torch OK', torch.__version__)"

# ---- 4. Attention backends ----
# Scripts must be present before the SageAttention step (it runs sage_check.py).
COPY scripts/ /opt/scripts/
RUN chmod +x /opt/scripts/*.sh

# FlashAttention-2: prebuilt, cxx11abiTRUE (matches manylinux_2_28 torch 2.8.0+cu128),
# sm_120 SASS baked in. Fallback to a source build if the URL is gone.
RUN pip install --no-cache-dir \
      "https://github.com/Dao-AILab/flash-attention/releases/download/v2.8.3.post1/flash_attn-2.8.3.post1%2Bcu12torch2.8cxx11abiTRUE-cp312-cp312-linux_x86_64.whl" \
   || pip install flash-attn==2.8.3.post1 --no-build-isolation

# SageAttention 2.2: COMPILE FROM SOURCE with the full arch list. Prebuilt community
# wheels (Kijai/thekie) import cleanly but their fused/fp8 kernels are NOT built for
# every arch -> "CUDA error: no kernel image is available" at RUNTIME on some cards
# (notably the fp8 path on RTX 4090 / sm_89). A CPU-only CI import gate can't catch
# that. Building here emits every kernel for Ampere (8.0/8.6), Ada / RTX 4090 (8.9)
# and Blackwell / RTX 5090 (12.0), so sage works on all target GPUs. nvcc comes from
# the devel base. A failed compile fails the build, so :latest never loses sage.
# Pinned: commits after this one change the kernels and start honouring the
# smooth_k=False that ComfyUI passes, which changes output. Move it only with a GPU test.
# The sed zero-fills keys past the end of a short (<64 token) sequence. Unpatched, the
# kernel reads stale memory there and can return NaN: noise or black output
# (woct0rdho/SageAttention #98). The grep fails the build if the line ever moves.
# Arch list narrowed to the target GPUs (Ada/RTX 4090 = 8.9, Blackwell/RTX 5090 =
# 12.0) to keep the compile within the CI runner's memory/time. Runner swap (added
# in build.yml) prevents nvcc OOM. On other GPUs sage isn't built -> SDPA fallback.
ARG SAGEATTENTION_SHA=d1a57a546c3d395b1ffcbeecc66d81db76f3b4b5
RUN git init -q /tmp/sage \
 && cd /tmp/sage \
 && git fetch -q --depth 1 https://github.com/thu-ml/SageAttention.git "$SAGEATTENTION_SHA" \
 && git checkout -q FETCH_HEAD \
 && sed -i 's/SharedMemFillMode::kNoFill>/SharedMemFillMode::kFillZero>/' csrc/qattn/attn_utils.cuh \
 && grep -q 'load_128b_async<cp_async::SharedMemFillMode::kFillZero>' csrc/qattn/attn_utils.cuh \
 && TORCH_CUDA_ARCH_LIST="8.9;12.0" EXT_PARALLEL=2 NVCC_APPEND_FLAGS="--threads 4" MAX_JOBS=4 \
    pip install --no-build-isolation . \
 && cd / && rm -rf /tmp/sage \
 && echo "SageAttention: source build OK"

# ---- 5. Pre-bake the ABI-sensitive set (lock it before node requirements run) ----
RUN uv pip install --no-cache --constraint /opt/constraints.txt \
      numpy numba llvmlite \
      transformers tokenizers huggingface-hub diffusers accelerate peft safetensors \
      protobuf mediapipe pillow scipy scikit-image scikit-learn \
      kornia timm sentencepiece einops matplotlib simpleeval \
      open-clip-torch clip-interrogator gguf ultralytics spandrel \
      onnx jupyterlab qwen-vl-utils \
 && cp /opt/scripts/sitecustomize.py /opt/venv/lib/python3.12/site-packages/comfy_numpy_compat.py \
 && echo "import comfy_numpy_compat" > /opt/venv/lib/python3.12/site-packages/comfy_numpy_compat.pth \
 && python -c "import numpy as np; np.float_"

# ---- 6. ComfyUI core (v0.49.3) ----
RUN git clone --depth 1 --branch v0.49.3 https://github.com/comfyanonymous/ComfyUI.git /ComfyUI
# ComfyUI's create_origin_only_middleware() (server.py) returns a bare, body-less
# 403 for ANY request carrying `Sec-Fetch-Site: cross-site`. That is exactly what
# a browser sends when you *click* the pod's ComfyUI link from the RunPod console
# (console.runpod.io -> *.proxy.runpod.net is cross-site), so the link looks
# broken while pasting the same URL works (that sends `none`). The body-less 403
# is why Firefox shows about:neterror and Chrome shows a generic HTTP ERROR 403.
# Relax it to allow safe top-level navigations (GET/HEAD + Sec-Fetch-Mode:
# navigate) only; every other cross-site request is still blocked, so the CSRF
# protection that actually matters (a random site POSTing to queue workflows)
# stays intact. Not yet fixed upstream.
# Upstream: https://github.com/Comfy-Org/ComfyUI/issues/16203
RUN python /opt/scripts/patch_server.py
WORKDIR /ComfyUI
RUN uv pip install --no-cache --constraint /opt/constraints.txt -r requirements.txt

# ---- 6b. Gate comfy-kitchen's CUDA probes on a backend that can actually run ----
# This image is torch cu128, so ComfyUI disables comfy-kitchen's cuda backend
# ("You need pytorch with cu130 or higher to use optimized CUDA operations") and
# every registry-dispatched comfy-kitchen op degrades to triton/eager. But
# int8_attention, flash_attention_decode and int8_decode bypass that registry, and every
# comfy-kitchen wheel ever published is a CUDA-13 build needing driver r580+, so on
# a pre-r580 RunPod host they launch a kernel that cannot load:
#   RuntimeError: detect_k_anchor kernel launch failed: CUDA driver version is
#   insufficient for CUDA runtime version      (MiniMax H3 / convrot VAE decode)
# The patcher appends a gate to the installed comfy_kitchen/__init__.py that makes
# those probes report unavailable exactly when the kernels cannot run, so ComfyUI
# takes its normal attention path. start.sh re-applies it, because updating ComfyUI
# inside a pod reinstalls comfy-kitchen and would otherwise undo this.
RUN python /opt/scripts/patch_ck_cuda_gate.py --require --report \
 && python /opt/scripts/patch_ck_cuda_gate.py --check

# ---- 7. Custom nodes: clone 29 @ pinned commits + install per policy ----
# (scripts already copied + chmod'd before step 4)
COPY node_pins.txt /opt/node_pins.txt

# ---- 8. opencv + onnxruntime FINAL normalization (single winner each) ----
# Same RUN as the nodes, so the replaced copies are not stored in a layer (~0.3 GB).
RUN bash /opt/scripts/install_nodes.sh /opt/node_pins.txt \
 && { pip uninstall -y opencv-python opencv-python-headless opencv-contrib-python opencv-contrib-python-headless onnxruntime onnxruntime-gpu || true; } \
 && uv pip install --no-cache opencv-contrib-python-headless==4.11.0.86 onnxruntime-gpu==1.22.0

# ---- 9. Wire ComfyUI-Manager protections (pip overrides, blacklist, config) ----
COPY pip_overrides.json /opt/pip_overrides.json
COPY pip_blacklist.list /opt/pip_blacklist.list
RUN python /opt/scripts/configure_manager.py /ComfyUI/user/__manager \
 && cp /opt/pip_overrides.json /ComfyUI/custom_nodes/ComfyUI-Manager/pip_overrides.json 2>/dev/null || true

# ---- 10. filebrowser (pinned binary; the get.sh installer URL 404s) ----
RUN curl -fsSL https://github.com/filebrowser/filebrowser/releases/download/v2.31.2/linux-amd64-filebrowser.tar.gz -o /tmp/fb.tgz \
 && tar -xzf /tmp/fb.tgz -C /usr/local/bin filebrowser \
 && chmod +x /usr/local/bin/filebrowser && rm -f /tmp/fb.tgz \
 && /usr/local/bin/filebrowser version \
 || echo "WARN: filebrowser install failed"

# ---- 11. Integrity checks (smoke_test fails the build; pip check is advisory) ----
COPY expected_packs.txt /opt/expected_packs.txt
RUN pip check || echo "NOTE: pip check reported advisory conflicts (expected: ultralytics/mediapipe want opencv-python; cv2 is provided by opencv-contrib-python-headless)"
RUN python /opt/scripts/smoke_test.py

# ---- 12. comfy-nodes CLI (keeps runtime-installed nodes across pod rebuilds).
# Not covered by the chmod in step 3 — that globs *.sh and this has no extension. ----
RUN chmod +x /opt/scripts/comfy-nodes \
 && ln -sf /opt/scripts/comfy-nodes /usr/local/bin/comfy-nodes \
 && comfy-nodes --help > /dev/null && echo "comfy-nodes OK"

# ---- 13. Entrypoint ----
RUN cp /opt/scripts/start.sh /opt/start.sh && chmod +x /opt/start.sh
EXPOSE 8188 8888 22 8080 8090
WORKDIR /ComfyUI
ENTRYPOINT ["/opt/start.sh"]
