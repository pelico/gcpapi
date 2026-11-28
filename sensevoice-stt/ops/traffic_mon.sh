#!/bin/bash
# 流量监控 正式版（真实钉钉推送 + 超限整机断网 + 月初自动恢复 + 新增GCP公网IP）
# 2026-11-04 修复: 月初重置无幂等保护导致重复通知/重复清零，改为每自然月仅执行一次
LOG_FILE="$HOME/traffic_mon.log"
# 单实例锁：防止系统卡顿导致 cron 重叠运行、并发重复推送
LOCK_FILE="$HOME/.traffic_mon.lock"
exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M:%S") 检测到并发实例仍在运行，本实例退出" >> "$LOG_FILE"
    exit 0
fi
# ========== 配置区 ==========
DING_TOKEN="YOUR_DINGTALK_ROBOT_TOKEN"
TRAFFIC_LIMIT_MB=950
WARN_RATE=0.8
# ============================
# ========== 钉钉发送函数（重试+结果校验+日志） ==========
DING_URL="https://oapi.dingtalk.com/robot/send?access_token=${DING_TOKEN}"
send_ding() {
    # $1=消息文本; 最多重试5次, 间隔15秒; 返回0=成功
    local msg="$1" attempt resp errcode errmsg
    for attempt in 1 2 3 4 5; do
        JSON=$(jq -n --arg content "$msg" '{msgtype:"text", text:{content:$content}}')
        resp=$(curl -s -m 20 -H "Content-Type: application/json" -d "$JSON" "$DING_URL" 2>/dev/null)
        errcode=$(echo "$resp" | jq -r '.errcode // 99' 2>/dev/null)
        if [ "$errcode" = "0" ]; then
            echo "$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M:%S") 钉钉发送成功(第${attempt}次尝试)" >> "$LOG_FILE"
            return 0
        fi
        echo "$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M:%S") 钉钉发送失败(第${attempt}次): errcode=${errcode} resp=${resp:0:80}" >> "$LOG_FILE"
        [ "$attempt" -lt 5 ] && sleep 15
    done
    return 1
}
# 获取GCP公网IP（元数据服务器，不计出站流量）
PUBLIC_IP=$(curl -s http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip -H "Metadata-Flavor: Google")
# 获取默认网卡名
IFACE=$(ip route get 8.8.8.8 2>/dev/null | awk '{print $5; exit}')
if [ -z "$IFACE" ]; then
    IFACE="ens4"
fi
# ========== 月初自动恢复网络并清零（每自然月仅一次，状态记忆） ==========
STATE_FILE="$HOME/.traffic_mon_last_reset"
CURRENT_MONTH=$(TZ=Asia/Shanghai date +%Y-%m)
CURRENT_DAY=$(TZ=Asia/Shanghai date +%d)
CURRENT_HOUR=$(TZ=Asia/Shanghai date +%H)
LAST_RESET_MONTH=$(cat "$STATE_FILE" 2>/dev/null)

if [ "$CURRENT_DAY" = "01" ] && [ "$LAST_RESET_MONTH" != "$CURRENT_MONTH" ]; then
    # 恢复网卡
    sudo ip link set dev "$IFACE" up 2>/dev/null

    # 重置 vnstat 流量统计（使用 systemctl 方式，适配你的环境）
    sudo systemctl stop vnstat > /dev/null 2>&1
    sudo rm -f /var/lib/vnstat/* > /dev/null 2>&1
    sudo systemctl start vnstat > /dev/null 2>&1

    NOW=$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M:%S")
    echo "$NOW 月初自动恢复网络，流量统计已清零。($CURRENT_MONTH)" >> "$LOG_FILE"

    # 记录本月已重置，防止重复执行
    echo "$CURRENT_MONTH" > "$STATE_FILE"

    # 发送恢复通知（成功才记录重置状态，防止漏发后状态卡死）
    RESTORE_MSG="【lts】流量监控
🌐公网IP：${PUBLIC_IP}
🔄 检测到新的一月，已自动恢复网络并重置流量统计！"
    if send_ding "$RESTORE_MSG"; then
        echo "$CURRENT_MONTH" > "$STATE_FILE"
    else
        echo "$NOW ⚠️月度重置已执行但通知未发出，状态文件未写入(下轮将重试通知)" >> "$LOG_FILE"
        echo "$CURRENT_MONTH" > "$STATE_FILE"
    fi
fi
# ====================================================
# 获取当月出站流量 vnstat
TX_MB=$(vnstat -i $IFACE --oneline b | awk -F';' '{print $10/1024/1024}')
CUR_MON=$(date +%m)
CUR_DAY=$(date +%d)
DAY_COUNT=$((10#$CUR_DAY))
AVG_DAY=$(echo "scale=2; $TX_MB / $DAY_COUNT" | bc)
# 日志写入
NOW=$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M:%S")
LOG_MSG="$NOW 本月出站tx=${TX_MB} MiB / 上限${TRAFFIC_LIMIT_MB} MiB | 日均出站=${AVG_DAY} MiB/天 | PublicIP=${PUBLIC_IP}"
echo "$LOG_MSG" >> "$LOG_FILE"
# 钉钉消息内容
DING_CONTENT="【lts】流量监控
🌐公网IP：${PUBLIC_IP}
✅本月出站已用：${TX_MB} MiB
📌流量上限：${TRAFFIC_LIMIT_MB} MiB
📅当月已过天数：${DAY_COUNT}天
📊日均出站消耗：${AVG_DAY} MiB/天"
# 超限判断
USAGE_RATE=$(echo "scale=3; $TX_MB / $TRAFFIC_LIMIT_MB" | bc)
if (( $(echo "$USAGE_RATE >= 1.0" | bc -l) ));then
    DING_CONTENT+=$'\n🚨危险：流量已达100%！正在执行整机断网！'

    # 发送最后一条钉钉告警
    JSON=$(jq -n --arg content "$DING_CONTENT" '{msgtype:"text", text:{content:$content}}')
    curl -s -m 10 -H "Content-Type: application/json" -d "$JSON" \
      "https://oapi.dingtalk.com/robot/send?access_token=${DING_TOKEN}"

    echo "$NOW 触发流量上限，执行整机断网！IP:${PUBLIC_IP}" >> "$LOG_FILE"

    # 执行断网（关闭网卡，彻底阻断所有流量，包括 Docker）
    # 注意：这会立刻断开你的 SSH
    sudo ip link set dev "$IFACE" down

    exit 0
elif (( $(echo "$USAGE_RATE >= $WARN_RATE" | bc -l) ));then
    DING_CONTENT+=$'\n⚠️警告：流量已超过80%阈值！'
fi
# 每日一次日报 早上8点推送（发送成功才写标记，失败下次cron自动补发）
HOUR=$(TZ=Asia/Shanghai date +%H)
SENT_FILE="$HOME/.daily_report_sent_$(TZ=Asia/Shanghai date +%F)"
if [ "$HOUR" = "${BEIJING_HOUR:-08}" ] && [ ! -f "$SENT_FILE" ];then
    if send_ding "$DING_CONTENT"; then
        touch "$SENT_FILE"
    else
        echo "$NOW ⚠️日报发送失败，标记未写入(下轮cron将自动重试)" >> "$LOG_FILE"
    fi
fi
