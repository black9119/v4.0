#!/usr/bin/env node
'use strict';
/**
 * 云侧推理网关：浏览器 ⇄ WebSocket ⇄ Python worker（真实 ONNX 链）
 *
 * 每个连接 spawn 一个 worker，裸帧转发：1920 float32 = 120ms @16k。
 * 同时提供 /stats 看服务端每块推理耗时。
 *
 * 运行：node server.js      （默认 3500 端口）
 */
const http = require('http');
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { WebSocketServer } = require('ws');

const PORT = Number(process.env.PORT || 3500);
const CHUNK_BYTES = 1920 * 4;
const WORKER = path.join(__dirname, 'infer_worker.py');

const stats = { chunks: 0, inferMsTotal: 0, inferMsMax: 0, lastMs: 0, startedAt: Date.now() };

const server = http.createServer((req, res) => {
  const url = req.url.split('?')[0];
  if (url === '/stats') {
    const avg = stats.chunks ? stats.inferMsTotal / stats.chunks : 0;
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    return res.end(JSON.stringify({
      chunks: stats.chunks,
      avgMs: +avg.toFixed(1),
      maxMs: +stats.inferMsMax.toFixed(1),
      lastMs: +stats.lastMs.toFixed(1),
      realtimeFactor: avg ? +(120 / avg).toFixed(2) : null,
      uptimeSec: Math.round((Date.now() - stats.startedAt) / 1000),
    }, null, 2));
  }
  const file = url === '/' ? '/cloud.html' : url;
  const full = path.join(__dirname, 'public', path.normalize(file).replace(/^(\.\.[/\\])+/, ''));
  fs.readFile(full, (err, data) => {
    if (err) { res.writeHead(404); return res.end('not found'); }
    const ext = path.extname(full);
    const mime = { '.html': 'text/html; charset=utf-8', '.js': 'application/javascript', '.css': 'text/css' }[ext] || 'application/octet-stream';
    res.writeHead(200, { 'Content-Type': mime, 'Cache-Control': 'no-store' });
    res.end(data);
  });
});

const wss = new WebSocketServer({ server });

wss.on('connection', (ws) => {
  console.log('[cloud] 客户端接入，启动 worker');
  const worker = spawn('python3', ['-u', WORKER], { stdio: ['pipe', 'pipe', 'pipe'] });
  let outBuf = Buffer.alloc(0);
  let pendingAt = 0;

  worker.stdout.on('data', (d) => {
    outBuf = Buffer.concat([outBuf, d]);
    while (outBuf.length >= CHUNK_BYTES) {
      const frame = outBuf.subarray(0, CHUNK_BYTES);
      outBuf = outBuf.subarray(CHUNK_BYTES);
      const ms = pendingAt ? (Date.now() - pendingAt) : 0;
      if (ms > 0) {
        stats.chunks++;
        stats.inferMsTotal += ms;
        stats.lastMs = ms;
        if (ms > stats.inferMsMax) stats.inferMsMax = ms;
      }
      if (ws.readyState === 1) ws.send(frame);
    }
  });

  worker.stderr.on('data', (d) => {
    const s = d.toString().trim();
    if (s) console.log('[worker]', s.slice(0, 300));
  });

  worker.on('exit', (code) => {
    console.log('[cloud] worker 退出', code);
    try { ws.close(); } catch (e) {}
  });

  ws.on('message', (raw) => {
    const buf = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
    if (buf.length !== CHUNK_BYTES) return;
    pendingAt = Date.now();
    worker.stdin.write(buf);
  });

  ws.on('close', () => {
    console.log('[cloud] 客户端断开');
    try { worker.kill(); } catch (e) {}
  });
});

server.listen(PORT, () => {
  console.log(`[cloud] 网关已启动 http://127.0.0.1:${PORT}  （/stats 看推理耗时）`);
});
