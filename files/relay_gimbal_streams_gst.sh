#!/usr/bin/env bash
# Jetson 硬件转码推流：H.265 RTSP -> nvv4l2decoder 硬解 -> VIC 旋转/缩放 -> nvv4l2h264enc 硬编 -> ZLM RTMP
# 与 ffmpeg 版并列部署，不修改/删除原 relay_gimbal_streams.sh。
# 依赖：Jetson (L4T) + gst-launch-1.0 + nvv4l2decoder/nvvidconv/nvv4l2h264enc + ffprobe
set -u

SOURCE_RTSP="${SOURCE_RTSP:-rtsp://__CAMERA_IP__:554/stream=1}"
TARGET_RTMP="${TARGET_RTMP:-rtmp://__CLOUD_ZLM__:1935/live/__GIMBAL_SN___visible}"
GST_BIN="${GST_BIN:-/usr/bin/gst-launch-1.0}"
FFPROBE_BIN="${FFPROBE_BIN:-/usr/bin/ffprobe}"
LOG_PREFIX="[gimbal_gst]"
CHECK_S="${CHECK_S:-5}"
CLOUD_CHECK_S="${CLOUD_CHECK_S:-30}"
CLOUD_GRACE_S="${CLOUD_GRACE_S:-30}"
# rtmp://host:1935/live/SN_visible -> rtsp://host:8554/live/SN_visible
CLOUD_CHECK_URL="${CLOUD_CHECK_URL:-$(printf '%s' "$TARGET_RTMP" | sed -E 's#^rtmp://([^:/]+):[0-9]+/#rtsp://\1:8554/#; s#^rtmp://([^/]+)/#rtsp://\1:8554/#')}"

log() { echo "$(date '+%F %T') ${LOG_PREFIX} $*"; }

relay_loop() {
  while true; do
    log "starting gstreamer relay at $(date '+%F %T') target=${TARGET_RTMP} cloud_check=${CLOUD_CHECK_URL}"
    "${GST_BIN}" -e \
      rtspsrc location="${SOURCE_RTSP}" protocols=tcp latency=100 ! \
      rtph265depay ! h265parse ! nvv4l2decoder ! \
      nvvidconv flip-method=2 ! \
      "video/x-raw(memory:NVMM),format=NV12,width=640,height=360" ! \
      videorate ! "video/x-raw(memory:NVMM),framerate=20/1" ! \
      nvv4l2h264enc bitrate=600000 control-rate=1 \
        iframeinterval=40 idrinterval=40 insert-sps-pps=true num-B-Frames=0 ! \
      h264parse ! flvmux streamable=true ! \
      rtmpsink location="${TARGET_RTMP}" sync=false &

    local gst_pid=$!
    local t0
    t0=$(date +%s)
    local cloud_fail=0
    local cloud_ticks=0

    trap 'kill -TERM "$gst_pid" 2>/dev/null || true; wait "$gst_pid" 2>/dev/null || true; exit 0' TERM INT

    while kill -0 "$gst_pid" 2>/dev/null; do
      sleep "$CHECK_S"
      cloud_ticks=$((cloud_ticks + 1))
      # 云端流在线检查：进程在但云端没流（旧 TCP 连接失效/管线卡死）时强制重连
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
            log "cloud stream offline -> kill gstreamer pid=${gst_pid}"
            kill -TERM "$gst_pid" 2>/dev/null || true
            sleep 2
            kill -9 "$gst_pid" 2>/dev/null || true
            break
          fi
        fi
      fi
    done

    wait "$gst_pid" 2>/dev/null
    local ec=$?
    trap - TERM INT
    log "gstreamer exited code=${ec} at $(date '+%F %T'), retrying in 5s"
    sleep 5
  done
}

cmd="${1:-run}"
case "$cmd" in
  run) relay_loop ;;
  *) echo "usage: $0 run"; exit 1 ;;
esac
