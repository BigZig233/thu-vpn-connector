#!/usr/bin/env bash
# 隧道看门狗：定时探测，断了自动重启连接器；仍不通就记录日志提示重新认证。
#
# 背景：aTrust 服务端不推 DNS，zju-connect 的 keep-alive 处于关闭状态，
# 网络抖动后可能出现「服务 active 但隧道半死」——进程在、端口在、流量不通。
# 这种情况 zju-connect 自己发现不了，需要外部探活。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAG="thu-vpn-connector-health"
PROBE_HOST="${PROBE_HOST:-166.111.8.28}"
PROBE_PORT="${PROBE_PORT:-53}"

probe() {
  timeout 8 nc -X 5 -x 127.0.0.1:1080 -w 6 -z "$PROBE_HOST" "$PROBE_PORT" >/dev/null 2>&1
}

if probe; then
  exit 0
fi

logger -t "$TAG" "隧道不通（$PROBE_HOST:$PROBE_PORT），重启服务"
systemctl restart thu-vpn-connector.service
sleep 10

if probe; then
  logger -t "$TAG" "重启后已恢复"
  exit 0
fi

logger -t "$TAG" "重启后仍不通：登录会话可能已过期，请运行 $ROOT/scripts/relogin.sh"
exit 1
