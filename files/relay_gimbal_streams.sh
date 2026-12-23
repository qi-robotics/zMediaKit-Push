#!/usr/bin/env bash
#
# 云台相机 RTSP -> ffmpeg 转 H264 -> 云端 ZLMediaKit RTMP（原始推流方式，无 WebRTC、无音频）
# 行为对齐远端 192.168.168.70 的 supervisor 程序 gimbal_camera_push。
set -u

SOURCE_RTSP="${SOURCE_RTSP:-rtsp://192.168.144.108:554/stream=1}"
TARGET_RTMP="${TARGET_RTMP:-rtmp://8.160.163.92:1935/live/H2P2607A0005_visible}"
FFMPEG_BIN="${FFMPEG_BIN:-/usr/bin/ffmpeg}"
LOG_PREFIX="[gimbal_camera_push]"

# 输出分辨率：默认 640x360；设 VIDEO_SCALE="" 则不缩放（按源分辨率推送）
VIDEO_SCALE="${VIDEO_SCALE:-640:360}"
VF_FILTER="null"
if [ -n "$VIDEO_SCALE" ]; then
  VF_FILTER="scale=${VIDEO_SCALE}"
fi

# ---- 卡死自愈看门狗 ----
# ffmpeg 用 -progress 每秒写一次进度文件；看门狗每 CHECK_S 秒检查 mtime，
# STALL_S 秒内无新进度即判定卡死 -> kill -9 -> 由 relay_loop 重连。
# 坑1: -stats_period 必须为 1（设 30 会让 progress 30s 才写一次，看门狗误杀）；
# 坑2: 不能给 rtsp 输入加 -rw_timeout（ffmpeg 4.4 不认这个选项，直接退出）；
# 坑3: trap TERM/INT 清理子 ffmpeg，否则 kill 后残留孤儿进程占住相机 RTSP 连接。
STALL_S="${STALL_S:-20}"
CHECK_S="${CHECK_S:-5}"
PROGRESS_FILE="${PROGRESS_FILE:-/tmp/gimbal_push_progress}"

# ---- 云侧存活探测（与 Jetson 2026-12-15 对齐）----
# 本地 progress 正常但 WiFi/路由切换导致旧 RTMP TCP 连接失效时，云端其实已经没流。
# 这里定期用 ffprobe 探测 ZLM 的 RTSP 出口；连续 3 次失败 -> kill -9 -> 外层循环重连。
FFPROBE_BIN="${FFPROBE_BIN:-/usr/bin/ffprobe}"
# 默认由 TARGET_RTMP 推导: rtmp://host:1935/live/SN_visible -> rtsp://host:8554/live/SN_visible
CLOUD_CHECK_URL="${CLOUD_CHECK_URL:-$(printf '%s' "$TARGET_RTMP" | sed -E 's#^rtmp://([^:/]+):[0-9]+/#rtsp://\1:8554/#; s#^rtmp://([^/]+)/#rtsp://\1:8554/#')}"
CLOUD_CHECK_S="${CLOUD_CHECK_S:-30}"
CLOUD_GRACE_S="${CLOUD_GRACE_S:-30}"

log() { echo "${LOG_PREFIX} $*"; }

# 前台常驻：拉流 -> 转码 -> RTMP 推送；ffmpeg 退出 / 卡死都自动重连
relay_loop() {
  while true; do
    rm -f "$PROGRESS_FILE"
    log "starting ffmpeg relay at $(date '+%F %T')"
    "${FFMPEG_BIN}" \
      -hide_banner \
      -loglevel info \
      -rtsp_transport tcp \
      -stimeout 5000000 \
      -i "${SOURCE_RTSP}" \
      -map 0:v:0 \
      -an \
      -vf "$VF_FILTER" \
      -c:v libx264 \
      -preset veryfast \
      -tune zerolatency \
      -pix_fmt yuv420p \
      -g 50 \
      -stats_period 1 \
      -progress "$PROGRESS_FILE" \
      -f flv \
      "${TARGET_RTMP}" &
    local ff_pid=$!
    local t0
    t0=$(date +%s)
    local cloud_fail=0
    local cloud_ticks=0

    trap 'kill -TERM "$ff_pid" 2>/dev/null; wait "$ff_pid" 2>/dev/null; exit 0' TERM INT

    # 看门狗：ffmpeg 还活着就周期性检查进度文件是否停滞
    while kill -0 "$ff_pid" 2>/dev/null; do
      sleep "$CHECK_S"
      if [ -f "$PROGRESS_FILE" ]; then
        local mtime age
        mtime="$(stat -c %Y "$PROGRESS_FILE" 2>/dev/null || echo 0)"
        age=$(( $(date +%s) - mtime ))
        if [ "$age" -ge "$STALL_S" ]; then
          log "STALL: no progress for ${age}s (threshold ${STALL_S}s), killing ffmpeg pid=${ff_pid}"
          kill -9 "$ff_pid" 2>/dev/null || true
          break
        fi
      fi

      # 云端流在线检查：progress 还在更新但旧 TCP 连接失效时，靠这里强制重连
      cloud_ticks=$((cloud_ticks + 1))
      if [ "$(( $(date +%s) - t0 ))" -ge "$CLOUD_GRACE_S" ] && \
         [ "$cloud_ticks" -ge "$((CLOUD_CHECK_S / CHECK_S))" ]; then
        cloud_ticks=0
        if timeout 8 "${FFPROBE_BIN}" -v error -rtsp_transport tcp \
          -show_entries stream=codec_name -of csv=p=0 "$CLOUD_CHECK_URL" >/dev/null 2>&1; then
          cloud_fail=0
        else
          cloud_fail=$((cloud_fail + 1))
          log "cloud stream offline ${cloud_fail}/3 url=${CLOUD_CHECK_URL}"
          if [ "$cloud_fail" -ge 3 ]; then
            log "cloud stream offline -> kill ffmpeg pid=${ff_pid}"
            kill -9 "$ff_pid" 2>/dev/null || true
            break
          fi
        fi
      fi
    done

    wait "$ff_pid" 2>/dev/null
    local ec=$?
    trap - TERM INT
    log "ffmpeg exited with code ${ec} at $(date '+%F %T'), retrying in 3s"
    sleep 3
  done
}

# ---- 以下 start/stop/status/restart 仅手动使用；systemd 走 run ----
PID_DIR="${PID_DIR:-/run/gimbal_push}"
pid_file() { echo "${PID_DIR}/gimbal_push.pid"; }

is_running() {
  local pf; pf="$(pid_file)"
  [[ -f "$pf" ]] && kill -0 "$(cat "$pf")" 2>/dev/null
}

start_daemon() {
  if is_running; then log "已在运行"; return 0; fi
  mkdir -p "$PID_DIR"
  nohup bash -c "$(declare -f relay_loop log); export SOURCE_RTSP='${SOURCE_RTSP}' TARGET_RTMP='${TARGET_RTMP}' FFMPEG_BIN='${FFMPEG_BIN}' FFPROBE_BIN='${FFPROBE_BIN}' VF_FILTER='${VF_FILTER}' PROGRESS_FILE='${PROGRESS_FILE}' STALL_S='${STALL_S}' CHECK_S='${CHECK_S}' CLOUD_CHECK_URL='${CLOUD_CHECK_URL}' CLOUD_CHECK_S='${CLOUD_CHECK_S}' CLOUD_GRACE_S='${CLOUD_GRACE_S}'; relay_loop" >>"${PID_DIR}/gimbal_push.log" 2>&1 &
  echo $! >"$(pid_file)"
  log "已启动 PID=$(cat "$(pid_file)")"
}

stop_daemon() {
  local pf; pf="$(pid_file)"
  if [[ -f "$pf" ]]; then
    local pid; pid="$(cat "$pf")"
    kill "$pid" 2>/dev/null || true
    sleep 0.5; kill -9 "$pid" 2>/dev/null || true
    rm -f "$pf"
  fi
  pkill -f "relay_gimbal_streams.sh (run|relay_loop)" 2>/dev/null || true
  log "已停止"
}

status_daemon() {
  if is_running; then echo "running (pid=$(cat "$(pid_file)"))"; else echo "stopped"; fi
}

cmd="${1:-run}"
case "$cmd" in
  run) relay_loop ;;
  start) start_daemon ;;
  stop) stop_daemon ;;
  restart) stop_daemon; sleep 1; start_daemon ;;
  status) status_daemon ;;
  *) echo "用法: $0 {run|start|stop|restart|status}"; exit 1 ;;
esac
