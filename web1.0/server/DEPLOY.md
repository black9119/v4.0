# 部署记录

## 一、当前状态（本云主机 `vm`）

| 项 | 值 |
|---|---|
| 部署时间 | 2026-12-23 |
| 主机 | Ubuntu 22.04.5 / 2 vCPU / 3.9 GB / Node v22.24.0 |
| 进程管理 | pm2，应用名 `rb-sfu`，fork 模式 1 实例 |
| 监听 | `0.0.0.0:3443`（HTTP + WebSocket 同端口） |
| 媒体端口 | UDP/TCP 40000-40200（按传输按需分配） |
| 对外地址 | `127.0.0.1`（本机回环，见下方限制说明） |
| 内存占用 | 服务进程 ~66 MB，mediasoup-worker ~12 MB |
| 自检结果 | **7 / 7 通过** |

自检覆盖：健康检查、Opus 能力、worker 存活、媒体端口分配与内核监听、
SFU 控制面、SFU 上行注册 → 下行订阅、P2P 全信令时序。

## 二、本机怎么访问

```bash
# 健康状态
curl http://127.0.0.1:3443/health

# P2P 调试页（浏览器双开，同一房间号即可互相通话）
http://127.0.0.1:3443/

# Mediasoup 调试页
http://127.0.0.1:3443/sfu-debug.html
```

## 三、限制：这台机器不能被手机直连

实测 NAT 行为（固定本地源端口，依次请求不同 STUN 服务器）：

```
stun.l.google.com:19302 -> 101.126.83.237:25922
stun.cloudflare.com:3478 -> 101.126.47.141:52985
stun.l.google.com:19302 -> 101.126.83.237:25922   ← 同目标可复现
```

换目标 IP 和端口同时变化 → 多网关 NAT 池，没有独享公网 IP。
WebRTC 客户端发来的 UDP 包落不到本机端口，ICE 必然失败。

另外 8080 端口被沙箱自带的 caddy 网关占用（`*:8080`），
且该网关只转发 HTTP，承载不了 WebRTC 的 UDP 媒体流。

**结论：这台机器适合做开发联调（信令、时序、日志、算法），
不适合承载真实通话。**真机通话需要下面第四节的服务器。

## 四、迁移到真实 VPS（有弹性公网 IP）

```bash
# 1. 上传代码（或直接 git clone 仓库）
git clone https://github.com/black9119/v4.0.git && cd v4.0/web1.0/server

# 2. 装 Node 22
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt install -y nodejs

# 3. 装依赖 + pm2
npm install --omit=dev
sudo npm i -g pm2

# 4. 配公网地址（必须写 EIP 本身）
cp .env.example .env
sed -i 's/^PUBLIC_IP=.*/PUBLIC_IP=<你的弹性公网IP>/' .env

# 5. 安全组 / 防火墙放行
#    TCP 3443           信令 + 调试页
#    UDP 40000-40200    媒体流
#    TCP 40000-40200    媒体流兜底（UDP 被封时走 TCP）
sudo ufw allow 3443/tcp && sudo ufw allow 40000:40200/udp && sudo ufw allow 40000:40200/tcp

# 6. 启动并自检
pm2 start ecosystem.config.js
./verify.sh

# 7. 手机浏览器先验证通路
http://<EIP>:3443/          ← 双开互打，能互相听到声音即为通路正常
```

第 7 步过了再上 iOS 端，否则 iOS 侧永远调不通（先排除网络，再排除代码）。

## 五、日常运维

```bash
cd web1.0/server

pm2 list                 # 状态
pm2 logs rb-sfu          # 实时日志
pm2 restart rb-sfu       # 重启
pm2 stop rb-sfu          # 停止

./start.sh daemon        # 不用 pm2 时的后台启动
./start.sh stop
./verify.sh              # 一键自检（7 项）
```

日志：`logs/out.log`（业务）、`logs/err.log`（异常）；pm2 自身日志在 `~/.pm2/logs/`。

## 六、常见故障对照

| 现象 | 原因 | 处理 |
|---|---|---|
| 手机连不上，`/health` 本机通 | 没设 PUBLIC_IP 或安全组没放行 UDP | 检查 `.env` 里 IP 是否为 EIP，云控制台放行 40000-40200/udp |
| ICE 一直 `checking` 后 `failed` | UDP 被运营商/防火墙拦 | 放行 TCP 3443 与 TCP 40000-40200，mediasoup 会走 TCP 候选 |
| `worker died` | 内存不足或端口被占 | 看 `logs/err.log`；确认 40000-40200 没被别的进程占用 |
| 双方都变声失败只有原声 | rb_voice 未起（iOS 侧） | 与服务端无关，看 App 日志 `Documents/rvc/voice.log` |
