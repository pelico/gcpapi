#!/bin/bash
# ============================================================================
# SenseVoice OpenAI 兼容 STT 适配器 —— 一键部署脚本
# 目标环境: GCP e2-micro (1GB RAM, Ubuntu 22.04+) / 任何 x86_64 或 armv7 小机
# 用法:
#   sudo SV_API_KEY=sk-xxx SV_ASR_TYPE=sensevoice bash install.sh
#   不传 SV_API_KEY 则自动生成随机密钥（结束后打印）
# ============================================================================
set -e

INSTALL_DIR="${INSTALL_DIR:-/home/$USER/sensevoice}"
SV_ASR_TYPE="${SV_ASR_TYPE:-sensevoice}"          # sensevoice(默认,最准) | zipformer(小模型)
SV_WORKERS="${SV_WORKERS:-1}"                     # 1GB 内存机器建议 1
MODEL_DIR="$INSTALL_DIR/models/sv-model"
ZIPFORMER_DIR="$INSTALL_DIR/models/zipformer"

echo "=== [1/7] 系统依赖 ==="
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg python3-venv curl

echo "=== [2/7] Python 环境 ==="
mkdir -p "$INSTALL_DIR" "$MODEL_DIR"
[ -d "$INSTALL_DIR/venv" ] || python3 -m venv "$INSTALL_DIR/venv"
"$INSTALL_DIR/venv/bin/pip" install -q -U pip
"$INSTALL_DIR/venv/bin/pip" install -q sherpa-onnx fastapi "uvicorn[standard]" python-multipart

echo "=== [3/7] 下载模型 ==="
if [ "$SV_ASR_TYPE" = "sensevoice" ]; then
    cd "$MODEL_DIR"
    curl -sSL --retry 5 -C - -o model.int8.onnx \
        "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-yue-2024-07-17/resolve/main/model.int8.onnx"
    curl -sSL --retry 5 -C - -o tokens.txt \
        "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-yue-2024-07-17/resolve/main/tokens.txt"
    # HF 不通时回退 GitHub 发布包
    if [ ! -s model.int8.onnx ]; then
        echo "--- HF 失败，回退 GitHub 发布包 ---"
        curl -sSL --retry 5 -C - -o sv.tar.bz2 \
            "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-yue-2024-07-17.tar.bz2"
        tar xjf sv.tar.bz2
        D=$(find . -name model.int8.onnx | head -1)
        [ -n "$D" ] && cp "$D" model.int8.onnx && cp "$(dirname "$D")/tokens.txt" tokens.txt
    fi
    [ -s model.int8.onnx ] && [ -s tokens.txt ] || { echo MODEL_MISSING; exit 1; }
    echo "sensevoice 模型 OK ($(stat -c %s model.int8.onnx) bytes)"
fi
# zipformer 小模型按需: SV_ASR_TYPE=zipformer 时下载
# https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-small-bilingual-zh-en-2023-02-16.tar.bz2

echo "=== [4/7] 安装 app.py ==="
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cp "$SCRIPT_DIR/app.py" "$INSTALL_DIR/app.py"

echo "=== [5/7] API 密钥 ==="
if [ -z "$SV_API_KEY" ]; then
    SV_API_KEY="sk-$(openssl rand -hex 24 2>/dev/null || python3 -c 'import secrets;print(secrets.token_hex(24))')"
    AUTO_GENERATED=1
fi

echo "=== [6/7] systemd 服务 ==="
# 绑定 172.18.0.1 (docker0 网关): 服务只暴露给 Caddy 容器，不经 0.0.0.0 直连公网
cat > /etc/systemd/system/sensevoice.service <<UNIT
[Unit]
Description=SenseVoice STT (OpenAI-compatible adapter)
After=network.target

[Service]
User=$USER
WorkingDirectory=$INSTALL_DIR
Environment=SV_MODEL_DIR=$MODEL_DIR
Environment=SV_ASR_TYPE=$SV_ASR_TYPE
Environment=SV_WORKERS=$SV_WORKERS
Environment=SV_API_KEY=$SV_API_KEY
# MemoryMax: 1GB 机器上的硬顶，防推理尖峰把机器拖进 swap 风暴
Environment=SV_MAX_PENDING=3
ExecStart=$INSTALL_DIR/venv/bin/uvicorn app:app --host 172.18.0.1 --port 8010 --workers 1
MemoryMax=550M
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now sensevoice

echo "=== [7/7] 等待模型加载并冒烟测试 ==="
# 1GB 小机加载模型需要 1~3 分钟
for i in $(seq 1 30); do
    sleep 10
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://172.18.0.1:8010/health 2>/dev/null || echo 000)
    echo "[$i] health=$CODE $(date +%H:%M:%S)"
    [ "$CODE" = "200" ] && break
done
[ "$CODE" = "200" ] || { echo HEALTH_TIMEOUT; journalctl -u sensevoice --no-pager | tail -20; exit 1; }

# 鉴权验证: 无密钥应 401
NOAUTH=$(curl -s -o /dev/null -w '%{http_code}' -X POST http://172.18.0.1:8010/v1/audio/transcriptions)
echo "noauth=$NOAUTH (期望 401)"

echo ""
echo "=========================================="
echo "部署完成"
[ -n "$AUTO_GENERATED" ] && echo "自动生成的 API Key: $SV_API_KEY"
echo "客户端配置 (OpenAI 兼容):"
echo "  base_url = https://你的域名/stt/v1   (Caddy 剥掉 /stt 前缀)"
echo "  api_key  = $SV_API_KEY"
echo "=========================================="
