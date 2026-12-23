#!/usr/bin/env bash
# 本地/服务器启动脚本
#   ./start.sh            前台启动
#   ./start.sh daemon     后台启动（nohup，日志写 logs/server.log）
#   ./start.sh stop       停止

set -euo pipefail
cd "$(dirname "$0")"

# 载入 .env（存在则用）
if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

export PORT="${PORT:-3443}"
export RTC_MIN_PORT="${RTC_MIN_PORT:-40000}"
export RTC_MAX_PORT="${RTC_MAX_PORT:-40200}"

if [ -n "${PUBLIC_IP:-}" ]; then
  export PUBLIC_IP
fi

if [ ! -d node_modules ]; then
  echo "[start] 首次运行，安装依赖..."
  npm install --no-audit --no-fund
fi

case "${1:-foreground}" in
  daemon)
    mkdir -p logs
    if [ -f logs/server.pid ] && kill -0 "$(cat logs/server.pid)" 2>/dev/null; then
      echo "[start] 已在运行 pid=$(cat logs/server.pid)"
      exit 0
    fi
    nohup node server.js >> logs/server.log 2>&1 &
    echo $! > logs/server.pid
    echo "[start] 后台启动 pid=$! 端口=$PORT 日志=logs/server.log"
    ;;
  stop)
    if [ -f logs/server.pid ]; then
      kill "$(cat logs/server.pid)" 2>/dev/null || true
      rm -f logs/server.pid
      echo "[start] 已停止"
    else
      pkill -f "node server.js" 2>/dev/null || true
      echo "[start] 已停止（按进程名）"
    fi
    ;;
  *)
    exec node server.js
    ;;
esac
