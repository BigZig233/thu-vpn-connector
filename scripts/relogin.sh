#!/usr/bin/env bash
# 重新完成一次清华统一身份 OAuth 认证，刷新 client_data.json。
#
# 为什么要这么绕：清华 aTrust 的授权码是一次性的，浏览器一旦访问回调地址，
# 服务端就把码消费掉，命令行再拿同一个码会报 invalid redirect url。
# 所以先用 /etc/hosts 把 vpn.tsinghua.edu.cn 指到本机，让浏览器拿到码却
# 发不出去；从浏览器会话文件里取出该码，再由 zju-connect 完成兑换。
#
# 为什么用独立 Edge 配置目录：主配置的 Edge 会复用已建立的连接 / 缓存 DNS，
# /etc/hosts 拦不住它（实测会把授权码直接送到真实服务器消费掉）。独立目录
# 没有旧连接和缓存，拦截稳定生效；SSO cookie 从主配置复制过去，通常无需
# 重新输密码，未登录时在弹出的窗口里登录即可。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin/zju-connect"
# 会话放在项目之外的私有目录，项目内不留任何隐私数据
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/thu-vpn-connector"
CID="$STATE_DIR/client_data.json"
AUTH_URL='https://oauth.tsinghua.edu.cn/thu-oauth/auth?scope=ATRUST&client_id=SSLVPN&redirect_uri=https%3A%2F%2Fvpn.tsinghua.edu.cn%2Fpassport%2Fv1%2Fauth%2FhttpsOauth2&response_type=code'
EDGE_DIR="$HOME/.config/microsoft-edge/Default"
EDGE_LOCAL="$HOME/.config/microsoft-edge/Local State"
EDGE_BIN="${EDGE_BIN:-microsoft-edge}"
PROFILE="$STATE_DIR/relogin-profile"
HOSTS_BAK="/tmp/thu-vpn-connector-hosts.$$"
LOG="$(mktemp)"

say() { printf '[relogin] %s\n' "$*"; }

cleanup() {
  # 关掉临时浏览器实例（里面拷了 cookie，不留着）
  pkill -f "user-data-dir=$PROFILE" 2>/dev/null || true
  if [ -f "$HOSTS_BAK" ]; then
    sudo -n cp "$HOSTS_BAK" /etc/hosts && say "已还原 /etc/hosts"
    # 备份是 sudo 创建、属主 root，在 /tmp 的粘滞位下用户删不掉
    sudo -n rm -f "$HOSTS_BAK"
  fi
  rm -rf "$PROFILE"
}
trap cleanup EXIT

say "备份 /etc/hosts 并临时屏蔽 vpn.tsinghua.edu.cn"
sudo -n cp /etc/hosts "$HOSTS_BAK"
grep -q 'vpn.tsinghua.edu.cn' /etc/hosts || \
  echo '127.0.0.1 vpn.tsinghua.edu.cn' | sudo -n tee -a /etc/hosts >/dev/null

say "准备独立 Edge 配置目录并复制登录 cookie"
rm -rf "$PROFILE"
mkdir -p "$PROFILE/Default"
cp "$EDGE_LOCAL" "$PROFILE/Local State" 2>/dev/null || true
cp "$EDGE_DIR"/Cookies* "$PROFILE/Default/" 2>/dev/null || true
cp "$EDGE_DIR/Preferences" "$PROFILE/Default/" 2>/dev/null || true

say "在独立窗口打开授权链接，请完成统一身份登录 + 二次认证"
say "登录后页面会显示“拒绝连接”，这是预期的：地址栏里的码不会被消费"
printf '\n%s\n\n' "$AUTH_URL"
setsid -f "$EDGE_BIN" --user-data-dir="$PROFILE" --no-first-run \
  --no-default-browser-check --new-window "$AUTH_URL" >/dev/null 2>&1 \
  || say "无法自动打开浏览器，请手动访问上面的链接"

say "等待授权码出现在临时会话文件里（最多 300 秒，Ctrl-C 可中止）"
CODE=""
for _ in $(seq 1 300); do
  # 只读会话文件；History 是活的 SQLite 库，二进制 grep 会匹配出相邻字节拼成的假码
  CODE="$(grep -a -o 'httpsOauth2?code=[a-f0-9]\{100,\}' \
    "$PROFILE"/Default/Sessions/* 2>/dev/null \
    | sed 's/.*code=//' | head -1 || true)"
  if [ -n "$CODE" ]; then break; fi
  sleep 1
done
if [ -z "$CODE" ]; then
  say "没等到授权码，已放弃（hosts 会自动还原）"
  exit 1
fi
say "已取得授权码（长度 ${#CODE}）"

# 先把临时浏览器关掉再放行 hosts，这样即使它还在重试也消费不到这个码
say "关闭临时浏览器并还原 /etc/hosts"
pkill -f "user-data-dir=$PROFILE" 2>/dev/null || true
sleep 1
cleanup
trap - EXIT

# 确认解析确实回到真实地址再让 zju-connect 去兑换，否则它可能仍解析到 127.0.0.1
for _ in $(seq 1 30); do
  RESOLVED="$(getent ahostsv4 vpn.tsinghua.edu.cn 2>/dev/null | awk 'NR==1{print $1}')"
  if [ -n "$RESOLVED" ] && [ "$RESOLVED" != "127.0.0.1" ]; then break; fi
  sleep 1
done
if [ -z "$RESOLVED" ] || [ "$RESOLVED" = "127.0.0.1" ]; then
  say "解析仍是本机地址（${RESOLVED:-空}），放弃兑换"
  exit 1
fi
say "解析已恢复：$RESOLVED"

say "停止服务并用新码完成兑换"
sudo -n systemctl stop thu-vpn-connector.service 2>/dev/null || true
timeout 40 "$BIN" -protocol atrust -server vpn.tsinghua.edu.cn -port 443 \
  -login-domain customOAuth74220 -auth-type auth/httpsOAuth2 \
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
