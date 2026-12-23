#!/usr/bin/env bash
#
# deploy.sh —— 一键把「云台相机 → 云端 ZLMediaKit」原始 RTMP 推流服务部署到任意目标机
# 推流逻辑与远端 192.168.168.70 的 supervisor 程序 gimbal_camera_push 完全一致（不启用 WebRTC）。
#
# 用法:
#   ./deploy.sh <user@host> <GIMBAL_SN> [CAMERA_IP] [CLOUD_ZLM]
#
# 参数:
#   user@host    目标机 SSH 地址 (必填)
#   GIMBAL_SN   设备序列号，仅作标识/日志用 (必填)
#   CAMERA_IP   云台相机 IP，默认 192.168.1.108 (可见光 :554/stream=1)
#   CLOUD_ZLM   云端 ZLMediaKit(RTMP) 地址，默认 8.160.163.92 (端口 1935)
#
# 环境变量 (可选):
#   SSHPASS     目标机登录密码；不填则用 ssh key / agent
#   PUSH_MODE   gst=启用 GStreamer 硬件转码(默认，需 Jetson)；ffmpeg=仅保留原软件方案
#
# 示例:
#   SSHPASS=123456 ./deploy.sh ub@192.168.168.70 H2P2607A0002
#   SSHPASS=123456 ./deploy.sh ub@192.168.168.70 H2P2607A0002 192.168.144.108 8.160.163.92
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FILES_DIR="$SCRIPT_DIR/files"

TARGET="${1:-}"
GIMBAL_SN="${2:-}"
CAMERA_IP="${3:-192.168.1.108}"
CLOUD_ZLM="${4:-8.160.163.92}"
PUSH_MODE="${PUSH_MODE:-gst}"

if [[ -z "$TARGET" || -z "$GIMBAL_SN" ]]; then
  grep -E '^#' "$0" | sed 's/^# \{0,1\}//'
  exit 1
fi

TARGET_USER="${TARGET%%@*}"
TARGET_HOST="${TARGET##*@}"
TARGET_HOME="/home/$TARGET_USER"

# ---------- SSH / SCP 封装 ----------
if [[ -n "${SSHPASS:-}" ]]; then
  SSH() { sshpass -p "$SSHPASS" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$@"; }
  SCP() { sshpass -p "$SSHPASS" scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$@"; }
else
  SSH() { ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$@"; }
  SCP() { scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$@"; }
fi

# 远端带 sudo 执行整条命令 (有 SSHPASS 时自动喂密码)
remote_sudo() {
  if [[ -n "${SSHPASS:-}" ]]; then
    SSH "$TARGET" "echo '${SSHPASS}' | sudo -S bash -c '$1'"
  else
    SSH "$TARGET" "sudo bash -c '$1'"
  fi
}

echo ">>> 目标: $TARGET  (user=$TARGET_USER, home=$TARGET_HOME)"
echo ">>> SN=$GIMBAL_SN  相机=$CAMERA_IP  云ZLM=$CLOUD_ZLM"

# ---------- 0. 连通性预检 (仅警告, 不阻断) ----------
echo ">>> 预检: 目标机可达性 / 相机端口 / 云ZLM RTMP 端口"
if ! SSH "$TARGET" "true" 2>/dev/null; then
  echo "!!! 无法 SSH 到 $TARGET，请检查地址/密钥/密码(SSHPASS)"; exit 1
fi
SSH "$TARGET" "
  for p in 554; do
    if timeout 3 bash -c \"cat < /dev/null > /dev/tcp/$CAMERA_IP/\$p\" 2>/dev/null; then echo \"    相机 $CAMERA_IP:\$p OPEN\"; else echo \"    相机 $CAMERA_IP:\$p 不通(警告)\"; fi
  done
  if timeout 3 bash -c \"cat < /dev/null > /dev/tcp/$CLOUD_ZLM/1935\" 2>/dev/null; then echo \"    云ZLM $CLOUD_ZLM:1935 OPEN\"; else echo \"    云ZLM $CLOUD_ZLM:1935 不通(警告)\"; fi
  which ffmpeg >/dev/null 2>&1 && echo '    ffmpeg 已安装' || echo '    ffmpeg 未安装(致命)'
"

# ---------- 1. 本地渲染模板 ----------
TMP="$(mktemp -d)"
render() {
  sed -e "s#__TARGET_USER__#$TARGET_USER#g" \
      -e "s#__TARGET_HOME__#$TARGET_HOME#g" \
      -e "s#__TARGET_HOST__#$TARGET_HOST#g" \
      -e "s#__GIMBAL_SN__#$GIMBAL_SN#g" \
      -e "s#__CAMERA_IP__#$CAMERA_IP#g" \
      -e "s#__CLOUD_ZLM__#$CLOUD_ZLM#g" \
      "$1" > "$2"
}
render "$FILES_DIR/relay_gimbal_streams.sh"       "$TMP/relay_gimbal_streams.sh"
render "$FILES_DIR/start_relay_gimbal_streams.sh"  "$TMP/start_relay_gimbal_streams.sh"
render "$FILES_DIR/relay_gimbal_streams_gst.sh"    "$TMP/relay_gimbal_streams_gst.sh"
render "$FILES_DIR/stream_network.yaml"           "$TMP/stream_network.yaml"
render "$FILES_DIR/patrol_gimbal_relay.service"    "$TMP/patrol_gimbal_relay.service"
render "$FILES_DIR/patrol_gimbal_relay_gst.service" "$TMP/patrol_gimbal_relay_gst.service"

# ---------- 2. 远端建目录 ----------
SSH "$TARGET" "mkdir -p $TARGET_HOME/nanshan_south/patrol_inspection/zlm/{scripts,conf,logs} $TARGET_HOME/nanshan_south/start_with_system/patrol"

# ---------- 3. 传文件 ----------
SCP "$TMP/relay_gimbal_streams.sh"       "$TARGET:$TARGET_HOME/nanshan_south/patrol_inspection/zlm/scripts/"
SCP "$TMP/relay_gimbal_streams_gst.sh"    "$TARGET:$TARGET_HOME/nanshan_south/patrol_inspection/zlm/scripts/"
SCP "$TMP/start_relay_gimbal_streams.sh"  "$TARGET:$TARGET_HOME/nanshan_south/start_with_system/patrol/"
SCP "$TMP/stream_network.yaml"           "$TARGET:$TARGET_HOME/nanshan_south/patrol_inspection/zlm/conf/"
SCP "$TMP/patrol_gimbal_relay.service"     "$TARGET:/tmp/patrol_gimbal_relay.service"
SCP "$TMP/patrol_gimbal_relay_gst.service" "$TARGET:/tmp/patrol_gimbal_relay_gst.service"

# ---------- 4. 权限 + 安装服务 (两套并存) ----------
SSH "$TARGET" "chmod +x $TARGET_HOME/nanshan_south/patrol_inspection/zlm/scripts/relay_gimbal_streams.sh $TARGET_HOME/nanshan_south/patrol_inspection/zlm/scripts/relay_gimbal_streams_gst.sh $TARGET_HOME/nanshan_south/start_with_system/patrol/start_relay_gimbal_streams.sh"
remote_sudo "cp /tmp/patrol_gimbal_relay.service /etc/systemd/system/ && cp /tmp/patrol_gimbal_relay_gst.service /etc/systemd/system/ && rm -f /tmp/patrol_gimbal_relay.service /tmp/patrol_gimbal_relay_gst.service"

# ---------- 5. 加载 + 开机自启 + 重启 ----------
# 默认 PUSH_MODE=gst：启用硬件转码服务、关闭旧服务的自启；旧文件原样保留以便回退。
if [[ "$PUSH_MODE" == "gst" ]]; then
  echo ">>> PUSH_MODE=gst: 启用 patrol_gimbal_relay_gst，禁用旧 patrol_gimbal_relay"
  remote_sudo "systemctl daemon-reload && systemctl disable patrol_gimbal_relay >/dev/null 2>&1 || true; systemctl stop patrol_gimbal_relay >/dev/null 2>&1 || true; systemctl enable patrol_gimbal_relay_gst && systemctl restart patrol_gimbal_relay_gst"
else
  echo ">>> PUSH_MODE=ffmpeg: 保持旧 patrol_gimbal_relay，禁用 patrol_gimbal_relay_gst"
  remote_sudo "systemctl daemon-reload && systemctl disable patrol_gimbal_relay_gst >/dev/null 2>&1 || true; systemctl stop patrol_gimbal_relay_gst >/dev/null 2>&1 || true; systemctl enable patrol_gimbal_relay && systemctl restart patrol_gimbal_relay"
fi

# ---------- 6. 验证 ----------
ACTIVE_SVC=patrol_gimbal_relay
[[ "$PUSH_MODE" == "gst" ]] && ACTIVE_SVC=patrol_gimbal_relay_gst
echo ">>> 等待 15s 让推流拉起..."
sleep 15
echo ">>> 服务状态 (gst / ffmpeg):"
SSH "$TARGET" "echo -n 'gst    : '; systemctl is-active patrol_gimbal_relay_gst 2>/dev/null || true; echo -n 'ffmpeg : '; systemctl is-active patrol_gimbal_relay 2>/dev/null || true"
echo ">>> 推流进程:"
SSH "$TARGET" "ps -eo pid,pcpu,etime,args --no-headers | grep -E 'gst-launch-1.0 -e|ffmpeg.*rtmp://' | grep -v grep | cut -c1-120 || echo '(无推流进程，请查 journalctl -u $ACTIVE_SVC)'"
echo ">>> 推流目标(rtmp):"
SSH "$TARGET" "ps -eo args --no-headers | grep -oE 'rtmp://[^ ]+' | grep -v grep | sort -u"
echo ">>> 云侧流探测 (ffprobe RTSP):"
CLOUD_CHECK="rtsp://${CLOUD_ZLM}:8554/live/${GIMBAL_SN}_visible"
SSH "$TARGET" "timeout 8 ffprobe -v error -rtsp_transport tcp -show_entries stream=codec_name,width,height,r_frame_rate -of default=nw=1 '$CLOUD_CHECK' 2>/dev/null || echo '    云侧暂未探测到流(刚启动或异常)'"
if [[ "$PUSH_MODE" == "gst" ]]; then
  echo ">>> 云侧存活看门狗已内置于 relay_gimbal_streams_gst.sh (CLOUD_GRACE_S=30s, CLOUD_CHECK_S=30s, 3 次失败重连)"
else
  echo ">>> 卡死自愈看门狗: 检查 progress 文件是否在更新"
  SSH "$TARGET" "
    pf=/tmp/gimbal_push_progress
    if [ -f \"\$pf\" ]; then
      a=\$(stat -c %Y \"\$pf\" 2>/dev/null || echo 0)
      echo \"    progress mtime age=\$((\$(date +%s)-a))s (STALL_S=\${STALL_S:-20}s, CHECK_S=\${CHECK_S:-5}s)\"
    else
      echo \"    progress 文件暂未生成（ffmpeg 刚启动或参数未生效，请稍后复查）\"
    fi
  "
fi

rm -rf "$TMP"
echo ">>> 部署完成。查看: ssh $TARGET 'systemctl status $ACTIVE_SVC'"
echo ">>> 回退到旧方案: ssh $TARGET 'sudo systemctl disable --now patrol_gimbal_relay_gst && sudo systemctl enable --now patrol_gimbal_relay'"
