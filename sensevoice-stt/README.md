# SenseVoice STT —— 1GB 小机上的自托管语音转写方案

在 GCP e2-micro（1GB 内存免费层 VM）上自托管 **OpenAI 兼容**的语音转写 API。
模型本地推理、无外部依赖、长期稳定运行（自 2026-11-10 上线，日均 20+ 小时持续服务）。

> 本目录与仓库根的 API 控制台前端相互独立。

## 架构

```
客户端 (rtsp-stt / OpenAI SDK / curl)
    │  POST /v1/audio/transcriptions  (multipart, Bearer key)
    ▼
Cloudflare CDN (代理+TLS)
    ▼
Caddy (Docker 容器, 80/443)
    │  handle_path /stt/* → 剥前缀反代
    ▼
uvicorn :8010  ← 绑定 172.18.0.1 (docker 网桥网关 IP)
    │             只有 Caddy 容器可达，0.0.0.0 不监听
    ▼
sherpa-onnx + SenseVoice-Small int8  (本地推理, 无外呼)
```

## 为什么是 SenseVoice int8

| 候选 | 1GB 机器上的表现 |
|---|---|
| whisper-medium / large | 内存爆炸，直接排除 |
| faster-whisper small | 可跑但延迟/内存都吃紧 |
| **SenseVoice-Small int8** | 模型 ~230MB，MemoryMax=550M 硬顶，中英日粤四语，中文准确率好，CPU 单请求亚实时 |

配套的内存手术（见 [调优记录](#调优记录)）让它在 1GB 机器上稳定常驻。

## 目录结构

```
sensevoice-stt/
├── README.md                  ← 本文档
├── app.py                     适配器主体（v3.2，含 Bearer 鉴权）
├── install.sh                 一键部署脚本
├── systemd/sensevoice.service systemd 单元（API key 为占位符）
├── caddy/Caddyfile            网关反代配置
└── ops/traffic_mon.sh         出站流量监控（钉钉告警+超限断网）
```

## 部署（3 条命令）

```bash
git clone https://github.com/pelico/gcpapi && cd gcpapi/sensevoice-stt
sudo SV_API_KEY=$(openssl rand -hex 24) SV_ASR_TYPE=sensevoice bash install.sh
# 不传 SV_API_KEY 会自动生成并在结束时打印
```

完成后客户端按 OpenAI 兼容方式对接：

```bash
curl https://你的域名/stt/v1/audio/transcriptions \
  -H "Authorization: Bearer <SV_API_KEY>" \
  -F file=@audio.wav -F model=sensevoice-small
```

Python (openai SDK):

```python
client = OpenAI(base_url="https://你的域名/stt/v1", api_key="<SV_API_KEY>")
text = client.audio.transcriptions.create(model="sensevoice-small", file=f).text
```

鉴权：仅转写端点校验 `Authorization: Bearer <SV_API_KEY>`；`/health`、`/v1/models` 公开（供监控）。

## 版本演进（全部踩坑换来的）

| 版本 | 日期 | 关键改动 |
|---|---|---|
| v1 | 2026-11-09 | 基础版：sherpa-onnx SenseVoice int8 + FastAPI |
| v2 | 2026-11-10 | 反幻觉：固定 `language=zh` 提示；语气词/单字/纯噪声返回空文本 |
| v3 | 2026-11-10 | 推理入线程池（`SV_WORKERS`），事件循环不再被阻塞，2 vCPU 吞吐翻倍 |
| v3.1 | 2026-11-12 | mlockall 钉死模型内存 + WAV 16k 快路径（跳过 ffmpeg 子进程，消除内存尖峰） |
| v3.2 | 2026-11-12 | `SV_ASR_TYPE=zipformer` 可切换 ~90MB 流式小模型（准确率降档换内存） |
| v3.2+ | 2026-11-14 | 转写端点加 Bearer 鉴权（公网白嫖防线） |

## 运行参数（环境变量）

| 变量 | 默认 | 说明 |
|---|---|---|
| `SV_ASR_TYPE` | sensevoice | `sensevoice`(最准) / `zipformer`(省内存) |
| `SV_WORKERS` | 1 | 推理线程数，1GB 机器 1；2vCPU 2GB 机器可 2 |
| `SV_API_KEY` | 空 | 空则不鉴权（不推荐公网暴露时留空） |
| `SV_FILTER` | 1 | 语气词/单字过滤开关 |
| `SV_LANGUAGE` | zh | 识别语种，`auto` 恢复自动 |
| `SV_MAX_PENDING` | 3 | 排队上限，超过直接 503（防超时重试活锁） |
| `SV_MLOCK` | 1 | mlockall 钉内存（需 `LimitMEMLOCK=infinity`） |

## 调优记录（1GB 内存的生存之道）

1. **模型常驻 RAM，别人去 swap**：`mlockall()` 把进程内存钉死物理内存，
   内核紧张时只换出其他进程（caddy/docker），推理永不抖。
2. **WAV 快路径**：客户端送 16kHz 单声道 s16le WAV 时直接 `wave` 读取，
   跳过 ffmpeg 转码子进程——这是内存尖峰的最大来源。
3. **systemd 双保险**：`MemoryMax=550M` 硬顶 + `Restart=on-failure` 自愈。
4. **503 门控**：`SV_MAX_PENDING` 限制并发排队。客户端超时重试会在队列里
   堆成活锁（超时→重试→更慢→再超时），宁可快速拒绝让客户端按退避节奏重发。
5. **只留必要服务**：同一台机器先后跑过 TTS/LibreTranslate，全部 OOM(137)
   收场。1GB 机器原则：一个 VM 只干一件事。

## 流量监控（ops/traffic_mon.sh）

免费层出站只有 1GB/月，超了真扣钱。脚本功能：

- 每 5 分钟 cron 读 vnstat 当月 tx，超 80% 钉钉警告、超 100% 整机断网（`ip link down`）
- 月初自动恢复网络并清零 vnstat

**两个血泪坑（已修，勿重蹈）：**

1. **必须 `vnstat -i <物理网卡>`**。不带 `-i` 时 vnstat 2.x 自动选「当天最活跃接口」，
   Docker 网桥（NAT 双向重复计数）流量一反超物理网卡，脚本就会突然改读网桥的
   月度累计——我们因此误报断网过一次（真实 693MiB 被读成 2687MiB）。
2. **月初清零别设时间窗**。原版要求「1 号当天且 ≥12 点」才清零，错过这一小时
   整月都不会重置。现已改为 1 号当天任意一轮执行（幂等保护）。

## 免费层成本账（2026-11 实测）

- e2-micro + 30G 标准盘 + 1GB 出站：免费
- ⚠️ **外部 IPv4 自 2025-02 起收费 $0.005/h（≈$3.6/月），免费层不含**——静态/临时同价
- 本机实测出站 ~25MiB/天（纯转写场景），月 ~800MiB，贴着 1GB 线
- 终极省钱路线：拆公网 IPv4，改 Cloudflare Tunnel（出站回连，$0 IP 费）

## 踩坑快查

| 现象 | 原因 → 处理 |
|---|---|
| 流量告警数字离谱大 | vnstat 未指定网卡读到 docker 网桥 → 加 `-i ens4` |
| VM 重启后域名 521 | 临时 IP 停机被回收 → 预留静态 IP 或上 Cloudflare Tunnel |
| 容器 Exited(137) | 内存不足被 OOM kill → 砍服务或限内存 |
| 客户端 401 | API key 不对；确认反代透传了 Authorization 头（Caddy 默认透传） |
| 转写越用越慢 | 客户端超时重试堆积 → 确认 SV_MAX_PENDING 生效 + 客户端退避 |
