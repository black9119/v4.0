#!/usr/bin/env node
'use strict';
/**
 * 本地 TURN 中继（验证用）
 *
 * 用途：证明「跑不通只是因为这台机器没有公网入口」——
 * 在本机放一个 TURN，把客户端强制成 relay-only（ICE_TRANSPORT_POLICY=relay），
 * 如果媒体仍然通，就说明生产环境只需要把 TURN 和 SFU 放到有公网 IP 的机器上即可，
 * 代码一行都不用改。
 *
 * 注意：node-turn 仅用于本机验证，生产请用 coturn。
 * 运行：node turn-test-server.js
 */

const Turn = require('node-turn');

const PORT = Number(process.env.TURN_PORT || 3478);
const USER = process.env.TURN_USERNAME || 'rbuser';
const PASS = process.env.TURN_PASSWORD || 'rbpass';
const REALM = process.env.TURN_REALM || 'rb.local';
// authMech: 'long-term' | 'none'（本机验证可用 none 排除凭据因素）
const AUTH = process.env.TURN_AUTH || 'long-term';

const server = new Turn({
  listeningPort: PORT,
  listeningIps: ['0.0.0.0'],
  relayIps: ['127.0.0.1'],
  minPort: Number(process.env.TURN_MIN_PORT || 50000),
  maxPort: Number(process.env.TURN_MAX_PORT || 50999),
  authMech: AUTH,
  realm: REALM,
  credentials: AUTH === 'none' ? {} : { [USER]: PASS },
  defaultAllocatetLifetime: 600,
  log: (msg) => console.log('[turn]', msg),
});

server.start(() => {
  console.log(`[turn] 已启动 udp/${PORT} realm=${REALM} user=${USER} relay端口 50000-50999`);
});

process.on('SIGINT', () => { server.stop(); process.exit(0); });
process.on('SIGTERM', () => { server.stop(); process.exit(0); });
