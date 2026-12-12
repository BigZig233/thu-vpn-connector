#!/usr/bin/env bash
# 安装/升级 thu-vpn-connector：准备二进制、渲染并注册 systemd 单元、启动服务。
#
# 单元是模板渲染的：仓库里不放个人路径与用户名，安装时替换 @HOME@ / @USER@。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin/zju-connect"
TEMPLATE="$ROOT/systemd/thu-vpn-connector.service.in"
UNIT_DST="/etc/systemd/system/thu-vpn-connector.service"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/thu-vpn-connector"
VERSION="${ZJU_CONNECT_VERSION:-v1.3.1}"
URL="https://github.com/Mythologyli/zju-connect/releases/download/${VERSION}/zju-connect-linux-amd64.zip"

say() { printf '[install] %s\n' "$*"; }

if [ ! -x "$BIN" ]; then
  say "下载 zju-connect ${VERSION}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 -o "$tmp/zju.zip" "$URL"
  unzip -oq "$tmp/zju.zip" -d "$tmp"
  install -m 0755 "$tmp/zju-connect" "$BIN"
else
  say "二进制已存在：$BIN"
fi

say "准备私有状态目录 $STATE_DIR"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
if [ ! -f "$STATE_DIR/client_data.json" ]; then
  say "尚无登录会话，安装完成后请运行 scripts/relogin.sh 完成首次认证"
fi

say "渲染 systemd 单元"
tmp_unit="$(mktemp)"
sed -e "s|@HOME@|$HOME|g" -e "s|@USER@|$(id -un)|g" "$TEMPLATE" > "$tmp_unit"
sudo -n install -m 0644 "$tmp_unit" "$UNIT_DST"
rm -f "$tmp_unit"
sudo -n systemctl daemon-reload
sudo -n systemd-analyze verify "$UNIT_DST" >/dev/null 2>&1 \
  || say "unit 校验有告警（可忽略，实际以 journal 为准）"

say "安装看门狗（每 3 分钟探活，断了自动重启）"
sudo -n install -m 0644 "$ROOT/systemd/thu-vpn-connector-health.timer" /etc/systemd/system/thu-vpn-connector-health.timer
tmp_health="$(mktemp)"
sed -e "s|@HOME@|$HOME|g" -e "s|@USER@|$(id -un)|g" "$ROOT/systemd/thu-vpn-connector-health.service.in" > "$tmp_health"
sudo -n install -m 0644 "$tmp_health" /etc/systemd/system/thu-vpn-connector-health.service
rm -f "$tmp_health"
sudo -n systemctl daemon-reload

say "启用并启动"
sudo -n systemctl enable --now thu-vpn-connector.service
sudo -n systemctl enable --now thu-vpn-connector-health.timer

sleep 3
systemctl --no-pager status thu-vpn-connector.service | head -6
say "自检：scripts/status.sh"
