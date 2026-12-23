# ZLMediaKit 推流部署工具包（原始 RTMP 推流方式，无 WebRTC）

把「云台相机 RTSP → 转码 H264 → 云端 ZLMediaKit RTMP」的推流服务，一键部署到任意目标机。
默认 `PUSH_MODE=gst` 使用 Jetson 硬件转码（与 `.63` 当前方案一致），原 ffmpeg 软件方案文件保留、
服务禁用；设 `PUSH_MODE=ffmpeg` 可只用旧方案。两套脚本/服务并存，互不影响。

ffmpeg 方案（旧，保留）：


- 拉相机 RTSP（可见光 `stream=1`）
- `-an` 去掉音频
- `-vf vflip` 上下翻转
- libx264 `preset veryfast` + `tune zerolatency`、`-pix_fmt yuv420p`、`-g 50`
- 以 `flv` 封装推到云端 ZLM 的 RTMP（默认 `rtmp://8.160.163.92:1935/live/H2P2607A0002_visible`）
- ffmpeg 退出后 `while` 循环自动重连；**ffmpeg 卡死（进程在但不出帧）时看门狗自动 `kill -9` 并重连**

### 卡死自愈看门狗（2026-11-27 增加）

与远端 Jetson `gimbal_camera_push` 对齐：ffmpeg 加 `-progress /tmp/gimbal_push_progress` 每秒写进度，
看门狗每 `CHECK_S`（默认 5s）检查一次 mtime，`STALL_S`（默认 20s）无新帧即杀掉重连。

- 三个关键坑已内置：`-stats_period 1`（必须，否则 progress 30s 才写一次导致误杀）；
  不给 rtsp 输入加 `-rw_timeout`（ffmpeg 4.4 不认）；`trap TERM/INT` 清理子 ffmpeg，避免孤儿进程占住相机连接。
- 参数可用环境变量覆盖：`STALL_S=30 CHECK_S=10 ./deploy.sh ...`（在目标机的服务环境里设）。
- 验证：部署后 `journalctl -u patrol_gimbal_relay | grep -E 'STALL|retrying'` 应无持续误杀；
  `ssh <目标> 'stat -c %Y /tmp/gimbal_push_progress'` 的时间应随时间前进。

### 云侧存活探测看门狗（2026-12-15 增加）

与 Jetson 上同一天的改动对齐：本地 progress 正常但 WiFi/路由切换导致旧 RTMP TCP 连接失效时，
云端其实已经没流。脚本在启动时等待 `CLOUD_GRACE_S`（默认 30s）后，每 `CLOUD_CHECK_S`（默认 30s）
用 `ffprobe` 探测 ZLM 的 RTSP 出口；连续 3 次失败即 `kill -9` ffmpeg，由外层循环重连。

- 探测地址 `CLOUD_CHECK_URL` 默认由 `TARGET_RTMP` 自动推导：
  `rtmp://host:1935/live/SN_visible` → `rtsp://host:8554/live/SN_visible`，也可直接用环境变量覆盖
  （在目标机的服务环境里设）。
- 验证：切网后日志应出现 `cloud stream offline 1/3 ...`，随后 `ffmpeg exited` + 新 `ffmpeg started`。

### Jetson 硬件转码方案（2026-12-16 增加，默认）

`PUSH_MODE=gst` 时部署 `relay_gimbal_streams_gst.sh` + `patrol_gimbal_relay_gst.service`，
并禁用旧服务自启（旧脚本/服务文件不动）。实测同一路 1280×720 H.265 输入：
软件 `libx264` 约 **30% 单核**，GStreamer `nvv4l2decoder`/`nvv4l2h264enc` 硬解硬编约 **6～7% 单核**。

- 管线：`rtspsrc → rtph265depay → h265parse → nvv4l2decoder → nvvidconv(flip=2,640×360) → videorate(20fps) → nvv4l2h264enc(600k,GOP40,无B帧) → h264parse → flvmux → rtmpsink`
- `nvvidconv` 放在 `videorate` 之前，保证 NVMM 格式协商稳定；输出 640×360 / 20fps / H.264 Baseline。
- 看门狗：进程退出 5s 重连；云侧 `ffprobe` 探测连续 3 次失败（宽限 30s、每 30s 一次）即 kill 重连。
- 前置：目标机为 Jetson，装有 `gst-launch-1.0` 及 `nvv4l2decoder`/`nvvidconv`/`nvv4l2h264enc`/`flvmux`/`rtmpsink`/`ffprobe`。
- 回退：`ssh <目标> 'sudo systemctl disable --now patrol_gimbal_relay_gst && sudo systemctl enable --now patrol_gimbal_relay'`。

> 说明：本工具**不启用 WebRTC**、不带音频。若播放端需要 WebRTC，由云端 ZLM
> 对这条 RTMP 流自动提供（不在本脚本范围）。

## 目录结构

```
zMediaKit推流/
├── deploy.sh                        # 一键部署脚本
├── README.md
└── files/                           # 要下发到目标机的文件(已模板化)
    ├── relay_gimbal_streams.sh       # ffmpeg 推流主脚本(前台 run / 可选 start/stop/status)
    ├── relay_gimbal_streams_gst.sh   # GStreamer 硬件转码主脚本(Jetson, 默认方案)
    ├── start_relay_gimbal_streams.sh # ffmpeg 方案的 systemd 启动包装
    ├── stream_network.yaml           # 源/目标地址参考配置(脚本以环境变量为准)
    ├── patrol_gimbal_relay.service    # ffmpeg 服务模板(保留/禁用)
    └── patrol_gimbal_relay_gst.service# GStreamer 服务模板(默认启用)
```

模板占位符：`__TARGET_USER__ __TARGET_HOME__ __TARGET_HOST__ __GIMBAL_SN__`
`__CAMERA_IP__ __CLOUD_ZLM__`，由 `deploy.sh` 渲染。

## 前置条件（目标机）

- 已装 `ffmpeg`、`curl`
- `PUSH_MODE=gst`（默认）还需 Jetson/L4T、gst-launch-1.0 及 `nvv4l2decoder`/`nvvidconv`/`nvv4l2h264enc` 插件
- 能访问相机 RTSP：`__CAMERA_IP__:554/stream=1`（gst 方案按 H.265 源流配置）
- 能访问云端 ZLMediaKit RTMP：`__CLOUD_ZLM__:1935`，以及 RTSP 出口 `:8554`（云侧看门狗用）

## 用法

```bash
cd ~/workspace/zMediaKit推流

# 最简：用密码登录，默认相机 192.168.1.108、云 8.160.163.92
SSHPASS=123456 ./deploy.sh ub@192.168.168.70 H2P2607A0002

# 自定义相机 IP / 云地址
SSHPASS=123456 ./deploy.sh ub@192.168.168.70 H2P2607A0002 192.168.144.108 8.160.163.92
```

参数顺序：`<user@host> <GIMBAL_SN> [CAMERA_IP] [CLOUD_ZLM]`

- `GIMBAL_SN`：设备序列号，仅作标识/日志（云上流名固定为 `live/H2P2607A0002_visible`）

## 部署后

- 服务名：`patrol_gimbal_relay`，已 `enable`（开机自启）
- 查看：`ssh <目标> 'systemctl status patrol_gimbal_relay'`
- 日志：`journalctl -u patrol_gimbal_relay` 或 `~/nanshan_south/patrol_inspection/zlm/logs/`
- 云端播放地址：`rtmp://8.160.163.92:1935/live/H2P2607A0002_visible`
  或 `rtsp://8.160.163.92:8554/live/H2P2607A0002_visible`

## 注意事项

- 与远端 supervisor `gimbal_camera_push` 二选一即可；若用本工具部署到已在跑 supervisor 的机器，
  请先停掉 supervisor 的 `gimbal_camera_push`，避免同一条 `live/H2P2607A0002_visible` 被推两次。
- 翻转：`stream_network.yaml` 的 `vf_filter` 默认 `vflip`；若相机朝向不同，改这里再部署
  （或直接改 `relay_gimbal_streams.sh` 里的 `-vf`）。
- 本工具只在目标机放「推流脚本」，不含本地 ZLMediaKit 二进制。
