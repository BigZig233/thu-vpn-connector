#!/usr/bin/env bash
# 连通性自检：服务、端口、隧道。
set -uo pipefail

ok=0

check() { # 名称 命令
  if eval "$2" >/dev/null 2>&1; then
    printf '  [ok]   %s\n' "$1"
  else
    printf '  [FAIL] %s\n' "$1"; ok=1
  fi
}

echo "thu-vpn-connector 状态："
check "systemd 服务运行中" "systemctl is-active --quiet thu-vpn-connector.service"
check "SOCKS5 监听 127.0.0.1:1080" "ss -lnt | grep -q '127.0.0.1:1080'"
check "HTTP 代理监听 127.0.0.1:1081" "ss -lnt | grep -q '127.0.0.1:1081'"
check "隧道可达校内 DNS 166.111.8.28:53" "timeout 8 nc -X 5 -x 127.0.0.1:1080 -w 6 -z 166.111.8.28 53"
check "隧道可达校内主机 166.111.154.117:33" "timeout 8 nc -X 5 -x 127.0.0.1:1080 -w 6 -z 166.111.154.117 33"

if [ "$ok" -eq 0 ]; then
  echo "全部通过"
else
  echo "存在失败项；会话可能过期，试试 scripts/relogin.sh"
fi
exit "$ok"
