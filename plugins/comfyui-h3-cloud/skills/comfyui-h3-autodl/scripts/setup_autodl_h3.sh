#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/root/miniconda3/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE_DIR="/root/autodl-tmp"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
COMFY_DIR="${BASE_DIR}/ComfyUI"
SHARED_MODELS="/root/autodl-fs/comfyui_models"
# AutoDL's base images ship an old Python, so ComfyUI gets its own conda environment.
# These are the versions this project was produced with (torch 2.15 = CUDA 13.2 build).
PY="/root/miniconda3/envs/comfy/bin/python"
TORCH_VERSION="${TORCH_VERSION:-2.15.0}"
PIP_IDX="https://mirrors.cloud.tencent.com/pypi/simple"
PIP_CACHE="${BASE_DIR}/.pip_cache"  # kept until the install succeeds, so a rerun does not download again
WITH_H3_IMAGE="${WITH_H3_IMAGE:-1}"
WITH_QWEN_T2I="${WITH_QWEN_T2I:-0}"
WITH_UPSCALE="${WITH_UPSCALE:-1}"
# Extra nodes for your own ComfyUI workflows. h3_client.py only uses ComfyUI's built-in nodes.
WITH_CUSTOM_NODES="${WITH_CUSTOM_NODES:-0}"
# The ComfyUI version this project was produced with. Newer versions may work but are not tested here.
COMFY_REF="${COMFY_REF:-v0.45.0}"
# AutoDL retired its GitHub accelerator, and GitHub is often unreachable from the instances: Gitee's mirror first.
# The commit check proves the mirror serves exactly the code of the GitHub tag.
COMFY_COMMIT="${COMFY_COMMIT:-$([ "${COMFY_REF}" = "v0.45.0" ] && echo 989d93d0d968e704c589ce0146bb18c77f6b50cc || true)}"
# Without a GPU the script stops before the background sync, so download straight to the shared storage
if ! nvidia-smi >/dev/null 2>&1; then DIRECT_SHARED=1; fi

echo "[1/6] Installing system tools (aria2, ffmpeg, git, curl)..."
if ! command -v aria2c >/dev/null 2>&1 || ! command -v ffmpeg >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y -qq aria2 ffmpeg git curl > /dev/null
fi

echo "[2/6] Getting ComfyUI ${COMFY_REF}..."

mkdir -p "${BASE_DIR}" "${SHARED_MODELS}"
cd "${BASE_DIR}"
if [ ! -d "${COMFY_DIR}" ]; then
  # Clone next to the target and rename, so an interrupted clone is not mistaken for a finished one
  rm -rf "${BASE_DIR}/ComfyUI.part"
  for repo in https://gitee.com/mirrors/ComfyUI.git https://github.com/comfyanonymous/ComfyUI.git; do
    rm -rf "${BASE_DIR}/ComfyUI.part"
    timeout 300 git -c advice.detachedHead=false clone --depth 1 --branch "${COMFY_REF}" "${repo}" "${BASE_DIR}/ComfyUI.part" && break
  done
  if [ -n "${COMFY_COMMIT}" ] && [ "$(git -C "${BASE_DIR}/ComfyUI.part" rev-parse HEAD)" != "${COMFY_COMMIT}" ]; then
    echo "ERROR: the downloaded ComfyUI is not the expected commit ${COMFY_COMMIT}"; exit 1
  fi
  mv "${BASE_DIR}/ComfyUI.part" "${COMFY_DIR}"
fi

mkdir -p "${COMFY_DIR}/custom_nodes"
if [ "${WITH_CUSTOM_NODES}" = "1" ]; then
cd "${COMFY_DIR}/custom_nodes"
for repo in \
  "https://github.com/city96/ComfyUI-GGUF.git" \
  "https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git" \
  "https://github.com/kijai/ComfyUI-KJNodes.git"; do
  name="$(basename "${repo}" .git)"
  if [ ! -d "${name}" ]; then
    git clone --depth 1 "${repo}" "${name}"
  fi
done
fi

dl() {
  local url="$1"
  local sub="$2"
  local out="$3"
  local local_dir="${COMFY_DIR}/models/${sub}"
  local shared_dir="${SHARED_MODELS}/${sub}"
  mkdir -p "${local_dir}" "${shared_dir}"

  # 1. If already cached in /root/autodl-fs/comfyui_models, link it immediately!
  if [ -s "${shared_dir}/${out}" ] && [ ! -f "${shared_dir}/${out}.aria2" ]; then
    echo "  -> [CACHE HIT] Linking ${out} from ${shared_dir}..."
    ln -sf "${shared_dir}/${out}" "${local_dir}/${out}"
    return 0
  fi

  # 2. If /root/autodl-tmp has <80GB free (e.g. Pro instance without local data disk), download directly to /root/autodl-fs
  local tmp_avail_kb
  tmp_avail_kb=$(df -Pk "${BASE_DIR}" | awk 'NR==2 {print $4}')
  if [ "${DIRECT_SHARED:-0}" = "1" ] || [ "${tmp_avail_kb:-0}" -lt 83886080 ]; then
    echo "  -> Downloading/Resuming ${out} directly into ${shared_dir}..."
    aria2c -c -x 16 -s 16 -k 1M --file-allocation=none --console-log-level=warn -d "${shared_dir}" -o "${out}" "${url}" || return 1
    ln -sf "${shared_dir}/${out}" "${local_dir}/${out}"
    return 0
  fi

  # 3. Otherwise download/resume (-c) in local NVMe SSD first
  if [ ! -s "${local_dir}/${out}" ] || [ -f "${local_dir}/${out}.aria2" ]; then
    echo "  -> Downloading/Resuming ${out}..."
    aria2c -c -x 16 -s 16 -k 1M --console-log-level=warn -d "${local_dir}" -o "${out}" "${url}" || return 1
  else
    echo "  -> [LOCAL HIT] ${out} already downloaded locally."
  fi
}

if [ "${WITH_UPSCALE}" = "1" ]; then
  dl "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth" \
     "upscale_models" "RealESRGAN_x2plus.pth" || echo "  [WARN] skipped: GitHub is not reachable. Only upscale --method esrgan needs this file."
  dl "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth" \
     "upscale_models" "RealESRGAN_x4plus_anime_6B.pth" || echo "  [WARN] skipped: GitHub is not reachable. Only upscale --method esrgan needs this file."
fi

echo "[3/6] Installing Python dependencies..."
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY || true

if [ ! -x "${PY}" ]; then
  echo "  -> Creating conda environment 'comfy' (Python 3.12)..."
  conda create -y -q -n comfy python=3.12 || conda create -y -q -n comfy --override-channels \
    -c https://mirrors.tuna.tsinghua.edu.cn/anaconda/cloud/conda-forge python=3.12
fi

if [ ! -f "${COMFY_DIR}/.deps_installed" ]; then
  cd "${COMFY_DIR}"
  # One command, so that the pinned torch and the matching torchvision are resolved together
  "${PY}" -m pip install --no-input --cache-dir "${PIP_CACHE}" -i "${PIP_IDX}" "torch==${TORCH_VERSION}" -r requirements.txt
  for req in "${COMFY_DIR}"/custom_nodes/*/requirements.txt; do
    if [ -f "${req}" ]; then
      "${PY}" -m pip install --no-input --cache-dir "${PIP_CACHE}" -i "${PIP_IDX}" -r "${req}" || true
    fi
  done
  touch "${COMFY_DIR}/.deps_installed"
  rm -rf "${PIP_CACHE:?}"
else
  echo "  -> [SKIP] Python dependencies already installed (.deps_installed)."
fi

echo "[4/6] Downloading models (WITH_H3_IMAGE=${WITH_H3_IMAGE}, WITH_QWEN_T2I=${WITH_QWEN_T2I}, WITH_UPSCALE=${WITH_UPSCALE})..."
MS_BASE="https://modelscope.cn/models"

# 4a. MiniMax H3 Video (quantized INT8-convrot + 8-step Turbo LoRA + NVFP4 Blackwell text encoder)
H3_MS="${MS_BASE}/Comfy-Org/MiniMax-H3/resolve/master"
dl "${H3_MS}/vae/minimax_h3_audio_vae_fp32.safetensors" \
   "vae" "minimax_h3_audio_vae_fp32.safetensors"
dl "${H3_MS}/vae/minimax_h3_video_vae_int8_convrot.safetensors" \
   "vae" "minimax_h3_video_vae_int8_convrot.safetensors"
dl "${H3_MS}/diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors" \
   "diffusion_models" "minimax_h3_fl2va_pruned_int8_convrot.safetensors"
dl "${H3_MS}/loras/minimax_h3_fl2v_turbo_8step_v1.0_comfyui_bf16.safetensors" \
   "loras" "minimax_h3_fl2v_turbo_8step_v1.0_comfyui_bf16.safetensors"
dl "${H3_MS}/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" \
   "text_encoders" "qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"
ln -sf qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors \
   "${COMFY_DIR}/models/text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors"

# 4b. MiniMax-H3-Image (6-step distilled T2I + multi-ref editing, shares Qwen3-VL-32B text encoder)
if [ "${WITH_H3_IMAGE}" = "1" ]; then
  H3IMG_MS="${MS_BASE}/Comfy-Org/MiniMax-H3-Image/resolve/master"
  dl "${H3IMG_MS}/diffusion_models/minimax_h3_image_pruned_int8_convrot.safetensors" \
     "diffusion_models" "minimax_h3_image_pruned_int8_convrot.safetensors"
  dl "${H3IMG_MS}/vae/minimax_h3_image_vae_fp16.safetensors" \
     "vae" "minimax_h3_image_vae_fp16.safetensors"
fi

# 4c. Qwen-Image-2512 T2I (optional; disabled by default when using MiniMax-H3-Image)
if [ "${WITH_QWEN_T2I}" = "1" ]; then
  QWEN_MS="${MS_BASE}/Comfy-Org/Qwen-Image_ComfyUI/resolve/master"
  dl "${QWEN_MS}/split_files/diffusion_models/qwen_image_2512_fp8_e4m3fn.safetensors" \
     "diffusion_models" "qwen_image_2512_fp8_e4m3fn.safetensors"
  dl "${QWEN_MS}/split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors" \
     "text_encoders" "qwen_2.5_vl_7b_fp8_scaled.safetensors"
  dl "${QWEN_MS}/split_files/vae/qwen_image_vae.safetensors" \
     "vae" "qwen_image_vae.safetensors"
  dl "${MS_BASE}/lightx2v/Qwen-Image-Lightning/resolve/master/Qwen-Image-Lightning-4steps-V1.0.safetensors" \
     "loras" "Qwen-Image-Lightning-4steps-V1.0.safetensors"
fi

# 4d. RelayVSR x2 1080p Video Super-Resolution
if [ "${WITH_UPSCALE}" = "1" ]; then
  VSR_MS="${MS_BASE}/Comfy-Org/RelayVSR/resolve/master"
  dl "${VSR_MS}/diffusion_models/relayvsr_x2_lightx2v_int8_convrot.safetensors" \
     "diffusion_models" "relayvsr_x2_lightx2v_int8_convrot.safetensors"
  dl "${VSR_MS}/vae/relayvsr_flash_vae_x2_fp32.safetensors" \
     "vae" "relayvsr_flash_vae_x2_fp32.safetensors"
fi

# Write helper script in shared storage for instant linking on any future AutoDL machine
cat << 'LINK_EOF' > "${SHARED_MODELS}/link_models.sh"
#!/usr/bin/env bash
set -euo pipefail
TARGET_COMFY="${1:-/root/autodl-tmp/ComfyUI}"
SHARED_ROOT="/root/autodl-fs/comfyui_models"
for sub in diffusion_models text_encoders vae loras upscale_models; do
  mkdir -p "${TARGET_COMFY}/models/${sub}"
  if [ -d "${SHARED_ROOT}/${sub}" ]; then
    for f in "${SHARED_ROOT}/${sub}"/*; do
      [ -e "$f" ] || continue
      ln -sf "$f" "${TARGET_COMFY}/models/${sub}/$(basename "$f")"
    done
  fi
done
if [ -e "${TARGET_COMFY}/models/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" ]; then
  ln -sf qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors \
     "${TARGET_COMFY}/models/text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
fi
echo "Linked shared models from ${SHARED_ROOT} -> ${TARGET_COMFY}/models"
LINK_EOF
chmod +x "${SHARED_MODELS}/link_models.sh"

# One start script for every later boot: --start-command "bash /root/autodl-fs/start_comfyui.sh"
cat << 'START_EOF' > /root/autodl-fs/start_comfyui.sh
#!/usr/bin/env bash
# Link the shared models, start the idle watchdog, start ComfyUI. Safe to run again.
# The service listens on the instance only: reach it through an SSH tunnel.
bash /root/autodl-fs/comfyui_models/link_models.sh
if ! nvidia-smi >/dev/null 2>&1; then echo "No GPU: ComfyUI not started."; exit 0; fi
if [ -f /root/autodl-fs/idle_watchdog.sh ]; then bash /root/autodl-fs/idle_watchdog.sh; fi
if curl -s -m 5 http://127.0.0.1:8188/system_stats >/dev/null; then echo "ComfyUI is already running."; exit 0; fi
cd /root/autodl-tmp/ComfyUI || exit 1
setsid nohup /root/miniconda3/envs/comfy/bin/python main.py --listen 127.0.0.1 --port 8188 --disable-dynamic-vram \
  > /root/autodl-tmp/comfyui.log 2>&1 < /dev/null &
echo "ComfyUI is starting, log: /root/autodl-tmp/comfyui.log"
START_EOF

# Install the idle watchdog when it was uploaded next to this script
if [ -f "${SCRIPT_DIR}/idle_watchdog.sh" ]; then
  sed 's/\r$//' "${SCRIPT_DIR}/idle_watchdog.sh" > /root/autodl-fs/idle_watchdog.sh
else
  echo "  [WARN] idle_watchdog.sh is not next to this script: later boots will NOT shut down when idle."
fi

echo "[5/6] Starting ComfyUI on port 8188 (--disable-dynamic-vram)..."
if ! nvidia-smi >/dev/null 2>&1; then
  echo "NO_GPU_DETECTED: Running in CPU/non-GPU mode. Dependencies & shared models are initialized!"
  exit 0
fi
pkill -f "python.*main.py" || true
sleep 1
cd "${COMFY_DIR}"
nohup "${PY}" main.py --listen 127.0.0.1 --port 8188 --disable-dynamic-vram > "${BASE_DIR}/comfyui.log" 2>&1 < /dev/null &

echo "[6/6] Waiting for ComfyUI HTTP readiness..."
for i in $(seq 1 90); do
  if curl -s http://127.0.0.1:8188/system_stats >/dev/null 2>&1; then
    echo "COMFYUI_READY_ON_8188"
    curl -s http://127.0.0.1:8188/system_stats | head -c 500
    echo ""
    echo "[Post] Launching background sync to persistent shared store (${SHARED_MODELS})..."
    nohup bash -c "
      failed=0
      for sub in diffusion_models text_encoders vae loras upscale_models; do
        mkdir -p '${SHARED_MODELS}'/\${sub}
        for src in '${COMFY_DIR}'/models/\${sub}/*.safetensors '${COMFY_DIR}'/models/\${sub}/*.pth; do
          [ -f \"\${src}\" ] && [ ! -L \"\${src}\" ] || continue
          base=\$(basename \"\${src}\")
          [ -f \"\${src}.aria2\" ] && continue
          dst='${SHARED_MODELS}'/\${sub}/\${base}
          if [ ! -s \"\${dst}\" ]; then
            echo \"[SYNC] Copying \${base} -> \${dst}...\"
            cp -f \"\${src}\" \"\${dst}.tmp\" && mv -f \"\${dst}.tmp\" \"\${dst}\"
          fi
          # Replace the local file with a link only when the shared copy is complete
          if [ \"\$(stat -c %s \"\${src}\")\" = \"\$(stat -c %s \"\${dst}\" 2>/dev/null)\" ]; then
            ln -sf \"\${dst}\" \"\${src}\"
          else
            echo \"[SYNC] FAILED: \${base} (is the shared storage full?)\"; failed=1
          fi
        done
      done
      [ \"\${failed}\" = 0 ] && echo \"[SYNC] All models cached in ${SHARED_MODELS} and symlinked.\"
    " > "${BASE_DIR}/sync_to_fs.log" 2>&1 < /dev/null &
    exit 0
  fi
  sleep 2
done

echo "ERROR: ComfyUI did not become ready within 180s"
tail -n 60 "${BASE_DIR}/comfyui.log" || true
exit 1
