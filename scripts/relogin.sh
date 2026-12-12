#!/usr/bin/env bash
# 重新完成一次清华统一身份 OAuth 认证，刷新 client_data.json。
#
# 为什么要这么绕：清华 aTrust 的授权码是一次性的，浏览器一访问回调地址，
# 服务端就把码消费掉了，命令行再拿同一个码会报 invalid redirect url。
# 所以先用 /etc/hosts 把 vpn.tsinghua.edu.cn 指到本机，让浏览器拿到码却
# 发不出去；从浏览器会话文件里取出该码，再由 zju-connect 完成兑换。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin/zju-connect"
# 会话放在项目之外的私有目录，项目内不留任何隐私数据
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/thu-vpn-connector"
CID="$STATE_DIR/client_data.json"
AUTH_URL='https://oauth.tsinghua.edu.cn/thu-oauth/auth?scope=ATRUST&client_id=SSLVPN&redirect_uri=https%3A%2F%2Fvpn.tsinghua.edu.cn%2Fpassport%2Fv1%2Fauth%2FhttpsOauth2&response_type=code'
EDGE_DIR="$HOME/.config/microsoft-edge/Default"
HOSTS_BAK="/tmp/thu-vpn-connector-hosts.$$"
LOG="$(mktemp)"

say() { printf '[relogin] %s\n' "$*"; }

cleanup() {
  if [ -f "$HOSTS_BAK" ]; then
    sudo -n cp "$HOSTS_BAK" /etc/hosts && say "已还原 /etc/hosts"
    rm -f "$HOSTS_BAK"
  fi
}
trap cleanup EXIT

codes_now() {
  grep -a -o 'httpsOauth2?code=[a-f0-9]\{100,\}' \
    "$EDGE_DIR"/Sessions/* "$EDGE_DIR"/History 2>/dev/null \
    | sed 's/.*code=//' | sort -u
}

say "记录现有授权码，避免误用旧码"
BEFORE="$(codes_now || true)"

say "备份 /etc/hosts 并临时屏蔽 vpn.tsinghua.edu.cn"
sudo -n cp /etc/hosts "$HOSTS_BAK"
grep -q 'vpn.tsinghua.edu.cn' /etc/hosts || \
  echo '127.0.0.1 vpn.tsinghua.edu.cn' | sudo -n tee -a /etc/hosts >/dev/null

say "打开授权链接，请在浏览器里完成统一身份登录 + 二次认证"
say "登录后页面会显示“拒绝连接”，这是预期的：地址栏里的码不会被消费"
printf '\n%s\n\n' "$AUTH_URL"
setsid xdg-open "$AUTH_URL" >/dev/null 2>&1 || say "无法自动打开浏览器，请手动访问上面的链接"

say "等待浏览器产生新的授权码（最多 300 秒，Ctrl-C 可中止）"
CODE=""
for _ in $(seq 1 300); do
  NEW="$(comm -13 <(printf '%s\n' "$BEFORE") <(codes_now) | tail -1 || true)"
  if [ -n "$NEW" ]; then CODE="$NEW"; break; fi
  sleep 1
done

if [ -z "$CODE" ]; then
  say "没等到新的授权码，已放弃（hosts 会自动还原）"
  exit 1
fi
say "已取得新授权码（长度 ${#CODE}）"

cleanup
trap - EXIT

say "停止服务并用新码完成兑换"
sudo -n systemctl stop thu-vpn-connector.service 2>/dev/null || true
timeout 40 "$BIN" -protocol atrust -server vpn.tsinghua.edu.cn -port 443 \
  -login-domain customOAuth74220 -auth-type auth/httpsOauth2 \
  -oauth2-code "$CODE" \
  -socks-bind 127.0.0.1:1080 -http-bind 127.0.0.1:1081 \
  -client-data-file "$CID" >"$LOG" 2>&1 &
PID=$!
for _ in $(seq 1 30); do
  if grep -qE 'Client data saved|SOCKS5 server listening' "$LOG" 2>/dev/null; then break; fi
  sleep 1
done
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

if grep -q 'Client data saved' "$LOG"; then
  say "会话已写入 $CID"
else
  say "兑换未成功，日志如下："
  tail -20 "$LOG"
  rm -f "$LOG"
  sudo -n systemctl start thu-vpn-connector.service || true
  exit 1
fi
rm -f "$LOG"

say "重新启动服务"
sudo -n systemctl start thu-vpn-connector.service
sleep 6
systemctl is-active thu-vpn-connector.service
"$ROOT/scripts/status.sh" || true
