#!/usr/bin/env bash
#
# 云台相机原始 RTMP 推流：供 systemd 前台拉起（不再等待 ZLM HTTP API / 不再做 WebRTC 代理）
set -u

PUSH_SCRIPT="${PUSH_SCRIPT:-__TARGET_HOME__/nanshan_south/patrol_inspection/zlm/scripts/relay_gimbal_streams.sh}"

# 默认推流参数，与远端 supervisor(gimbal_camera_push) 一致；可被环境变量覆盖
export SOURCE_RTSP="${SOURCE_RTSP:-rtsp://192.168.144.108:554/stream=1}"
export TARGET_RTMP="${TARGET_RTMP:-rtmp://8.160.163.92:1935/live/H2P2607A0005_visible}"

exec "$PUSH_SCRIPT" run
