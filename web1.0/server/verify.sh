#!/usr/bin/env bash
# 一键自检：控制面 + 端口 + 信令时序 + SFU 链路
#   ./verify.sh             服务已在跑时只测
#   ./verify.sh --start     没跑就先起一个临时实例，测完关掉

set -uo pipefail
cd "$(dirname "$0")"

PORT="${PORT:-3443}"
URL="ws://127.0.0.1:${PORT}"
PASS=0
FAIL=0
TMP_PID=""

say()  { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS+1)); say "  ✓ $*"; }
bad()  { FAIL=$((FAIL+1)); say "  ✗ $*"; }

cleanup() {
  if [ -n "$TMP_PID" ]; then kill "$TMP_PID" 2>/dev/null || true; fi
}
trap cleanup EXIT

alive() { curl -s --max-time 2 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; }

if ! alive; then
  if [ "${1:-}" = "--start" ]; then
    say "[verify] 启动临时实例（端口 $PORT）..."
    PUBLIC_IP=127.0.0.1 PORT="$PORT" node server.js >/tmp/rb-sfu-verify.log 2>&1 &
    TMP_PID=$!
    for _ in $(seq 1 40); do alive && break; sleep 0.5; done
    alive || { bad "临时实例启动失败，见 /tmp/rb-sfu-verify.log"; exit 1; }
  else
    bad "服务未在 127.0.0.1:${PORT} 运行（可用 ./verify.sh --start）"
    exit 1
  fi
fi

say ""
say "[1] 健康检查"
H=$(curl -s --max-time 3 "http://127.0.0.1:${PORT}/health")
echo "$H" | grep -q '"ok": true' && ok "health ok" || bad "health 异常"
echo "$H" | grep -q 'audio/opus' && ok "Opus 编码可用" || bad "缺少 opus"
WORKER_PID=$(echo "$H" | grep -o '"workerPid": [0-9]*' | grep -o '[0-9]*')
[ -n "$WORKER_PID" ] && ok "worker 在跑 pid=$WORKER_PID" || bad "取不到 worker pid"

say ""
say "[2] 媒体端口分配"
if SIGNAL_URL="$URL" RTC_MIN_PORT="${RTC_MIN_PORT:-40000}" RTC_MAX_PORT="${RTC_MAX_PORT:-40200}" \
   node port-check.js >/tmp/rb-sfu-port.log 2>&1; then
  ok "建传输后内核确实在 40xxx 监听（$(grep -oE '监听 UDP [0-9]+' /tmp/rb-sfu-port.log | head -1 | awk '{print "UDP "$3}')）"
else
  bad "媒体端口异常（/tmp/rb-sfu-port.log）"
fi

say ""
say "[3] SFU 控制面"
if node smoke-test.js >/tmp/rb-sfu-smoke.log 2>&1; then ok "smoke-test 通过"; else bad "smoke-test 失败（/tmp/rb-sfu-smoke.log）"; fi

say ""
say "[4] SFU 信令链路"
if SIGNAL_URL="$URL" node signal-test.js >/tmp/rb-sfu-signal.log 2>&1; then
  ok "signal-test 通过（上行注册 → 下行订阅）"
else
  bad "signal-test 失败（/tmp/rb-sfu-signal.log）"
fi

say ""
say "[5] P2P 信令时序"
if SIGNAL_URL="$URL" node p2p-test.js >/tmp/rb-sfu-p2p.log 2>&1; then
  ok "p2p-test 通过（入房/主叫/offer/answer/ICE/挂断/掉线）"
else
  bad "p2p-test 失败（/tmp/rb-sfu-p2p.log）"
fi

say ""
say "=== 通过 $PASS / 失败 $FAIL ==="
[ "$FAIL" -eq 0 ] || exit 1
