#!/usr/bin/env node
// CI 用的假 dsh：写一条带 token 的启动行、按 token 换 dsh-auth cookie，
// 并在 /api/remote.mux 上提供一个最小的 WebSocket 流（open → item → end）。
import { createServer } from 'node:http';
import { appendFileSync, mkdirSync } from 'node:fs';
import { createHash, randomBytes } from 'node:crypto';
import { homedir } from 'node:os';
import { join } from 'node:path';

const port = Number(process.env.PORT ?? 3080);
const PING_INTERVAL_MS = Number(process.env.PING_INTERVAL_MS ?? 2000);
const MISSED_PING_LIMIT = 2;
let token = randomBytes(32).toString('base64url');
const dshHome = process.env.DSH_HOME ?? join(homedir(), '.dsh');
mkdirSync(dshHome, { recursive: true });
appendFileSync(join(dshHome, 'dsh-web.log'), `dsh web: http://127.0.0.1:${port}/?token=${token}\n`);

// 第一次成功调用后 3 秒换一次 token，模拟 dsh 重启后的凭据失效。
let rotationScheduled = false;
function scheduleRotation() {
  if (rotationScheduled) return;
  rotationScheduled = true;
  setTimeout(() => {
    token = randomBytes(32).toString('base64url');
    appendFileSync(join(dshHome, 'dsh-web.log'), `dsh web: http://127.0.0.1:${port}/?token=${token}\n`);
  }, 3000);
}

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function requestFence(req) {
  const hostHeader = typeof req.headers.host === 'string' ? req.headers.host.toLowerCase() : '';
  if (!hostHeader) return { ok: false, status: 403, body: 'forbidden' };
  let authority;
  let hostname;
  try {
    const parsed = new URL(`http://${hostHeader}`);
    authority = parsed.host.toLowerCase();
    hostname = parsed.hostname.toLowerCase();
  } catch {
    return { ok: false, status: 403, body: 'forbidden' };
  }
  const loopback = hostname === 'localhost' || hostname === '::1' || hostname === '[::1]' || /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(hostname);
  if (!loopback) return { ok: false, status: 403, body: 'forbidden' };
  if (String(req.headers['sec-fetch-site'] ?? '').toLowerCase() === 'cross-site') {
    return { ok: false, status: 403, body: 'forbidden' };
  }
  const origin = req.headers.origin;
  if (origin !== undefined) {
    try {
      if (new URL(origin).host.toLowerCase() !== authority) {
        return { ok: false, status: 403, body: 'forbidden' };
      }
    } catch {
      return { ok: false, status: 403, body: 'forbidden' };
    }
  }
  return { ok: true, authority };
}

function cookieNameFor(authority) {
  return 'dsh-auth-' + createHash('sha256').update(authority).digest('base64url');
}

function cookieOk(req, authority) {
  const expected = cookieNameFor(authority);
  const raw = typeof req.headers.cookie === 'string' ? req.headers.cookie : '';
  for (const part of raw.split(';')) {
    const trimmed = part.trim();
    const eq = trimmed.indexOf('=');
    if (eq < 0) continue;
    if (trimmed.slice(0, eq) === expected && trimmed.slice(eq + 1) === token) return true;
  }
  return false;
}

function isJsonContentType(value) {
  return typeof value === 'string' && value.split(';', 1)[0].trim().toLowerCase() === 'application/json';
}

function sendJson(res, payload) {
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(JSON.stringify(payload));
}

function replyRpc(res, rpcId, result) {
  sendJson(res, { type: 'server-response', rpcId, result });
}

function rpcError(res, rpcId, code, message) {
  replyRpc(res, rpcId, { ok: false, error: { code, message, details: {} } });
}

function argsMatch(method, args) {
  const keys = Object.keys(args);
  if (method === 'session/list') {
    // 现有 probe 的 DshRPC.call 默认 args 为 {}；真实 dsh 请求是 {_request:{...}}。
    if (keys.length === 0) return true;
    return keys.length === 1 && keys[0] === '_request' && isPlainObject(args._request);
  }
  if (method === 'session/follow') {
    // 现有 probe 的 DshMux.open 默认 args 为 {}；真实 dsh 请求是 {request:{...}}。
    if (keys.length === 0) return true;
    return keys.length === 1 && keys[0] === 'request' && isPlainObject(args.request);
  }
  if (method === 'session/big') return keys.length === 0;
  return true;
}

function writeBigResponse(res, rpcId) {
  // 大响应回归：真实 session/list 约 1 MB，用来暴露转发层截断/丢字节。
  const items = Array.from({ length: 2000 }, (_, i) => ({
    sessionId: 'session-big-' + String(i).padStart(4, '0'),
    updatedAt: 1792937037475 + i,
    agentAvailable: true,
    formatStatus: 'current',
    running: false,
    blank: false,
    cwd: '/tmp/big-project',
    title: 'big response probe ' + 'x'.repeat(180),
  }));
  // 分块写、不设 Content-Length：与真实 dsh 的 chunked 传输一致。
  const body = JSON.stringify({ type: 'server-response', rpcId, result: { ok: true, value: { items } } });
  res.writeHead(200, { 'content-type': 'application/json' });
  for (let offset = 0; offset < body.length; offset += 64 * 1024) {
    res.write(body.slice(offset, offset + 64 * 1024));
  }
  res.end();
}

const server = createServer((req, res) => {
  const url = new URL(req.url ?? '/', 'http://127.0.0.1');
  const fence = requestFence(req);

  if (req.method === 'POST' && url.pathname.startsWith('/api/')) {
    if (!fence.ok) { res.writeHead(fence.status).end(fence.body); return; }
    if (!cookieOk(req, fence.authority)) { res.writeHead(401).end('unauthorized'); return; }
    if (!isJsonContentType(req.headers['content-type'])) {
      res.writeHead(415).end('content type must be application/json');
      return;
    }
    let raw = '';
    req.on('data', (chunk) => { raw += chunk; });
    req.on('end', () => {
      let request;
      try { request = JSON.parse(raw); } catch {
        rpcError(res, 'invalid-request', 'gateway/bad-request', 'invalid client-request message');
        return;
      }
      if (!isPlainObject(request)
        || request.type !== 'client-request'
        || typeof request.rpcId !== 'string'
        || typeof request.method !== 'string'
        || !isPlainObject(request.payload)) {
        const rpcId = isPlainObject(request) && typeof request.rpcId === 'string' ? request.rpcId : 'invalid-request';
        rpcError(res, rpcId, 'gateway/bad-request', 'invalid client-request message');
        return;
      }
      const { rpcId, method, payload } = request;
      let pathMethod = url.pathname.slice('/api/'.length);
      try { pathMethod = decodeURIComponent(pathMethod); } catch { /* keep raw */ }
      if (method !== pathMethod) {
        rpcError(res, rpcId, 'gateway/bad-request', 'method does not match path');
        return;
      }
      if (!isPlainObject(payload)
        || Object.keys(payload).length !== 1
        || !Object.prototype.hasOwnProperty.call(payload, 'args')
        || !isPlainObject(payload.args)) {
        rpcError(res, rpcId, 'gateway/internal', 'Remote payload must contain exactly one plain-object args field');
        return;
      }
      const args = payload.args;
      if (method === 'session/list') {
        if (!argsMatch(method, args)) {
          rpcError(res, rpcId, 'gateway/arguments-invalid', 'session/list: args fields do not match the descriptor');
          return;
        }
        scheduleRotation();
        replyRpc(res, rpcId, { ok: true, value: { items: [] } });
      } else if (method === 'session/big') {
        if (!argsMatch(method, args)) {
          rpcError(res, rpcId, 'gateway/arguments-invalid', 'session/big: args fields do not match the descriptor');
          return;
        }
        writeBigResponse(res, rpcId);
      } else {
        replyRpc(res, rpcId, { ok: false, error: { code: 'gateway/not-found', message: 'unknown endpoint ' + method, details: {} } });
      }
    });
    return;
  }

  if (req.method === 'GET' && url.pathname === '/') {
    if (!fence.ok) { res.writeHead(fence.status).end(fence.body); return; }
    const tokens = url.searchParams.getAll('token');
    if (tokens.length === 1 && tokens[0] === token) {
      res.writeHead(303, {
        location: './',
        'cache-control': 'no-store',
        'set-cookie': `${cookieNameFor(fence.authority)}=${token}; Max-Age=2592000; Path=/; HttpOnly; SameSite=Strict`,
      });
      res.end();
      return;
    }
    // 与真实 dsh 的 authorizeIndex 一致：有效 cookie 也能进根路径（App 复用登录时先探这一下）。
    if (cookieOk(req, fence.authority)) {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
      res.end('fake dsh index');
      return;
    }
    res.writeHead(401).end('dsh web authentication required; reopen the URL printed by dsh web.');
    return;
  }

  if (req.method === 'GET' && url.pathname === '/api/remote.mux') {
    res.writeHead(404).end('not found');
    return;
  }

  res.writeHead(401).end('unauthorized');
});

function serverFrame(opcode, payload) {
  const length = payload.length;
  let header;
  if (length < 126) {
    header = Buffer.from([0x80 | opcode, length]);
  } else if (length <= 0xffff) {
    header = Buffer.from([0x80 | opcode, 126, (length >> 8) & 0xff, length & 0xff]);
  } else {
    const ext = Buffer.alloc(8);
    ext.writeBigUInt64BE(BigInt(length));
    header = Buffer.concat([Buffer.from([0x80 | opcode, 127]), ext]);
  }
  return Buffer.concat([header, payload]);
}

function closeFrame(code) {
  const payload = Buffer.alloc(2);
  payload.writeUInt16BE(code, 0);
  return serverFrame(0x8, payload);
}

function validateOpen(frame, streamId) {
  if (!isPlainObject(frame)) return false;
  const keys = Object.keys(frame).sort();
  if (keys.join(',') !== ['endpoint', 'payload', 'streamId', 'type'].join(',')) return false;
  if (frame.type !== 'open') return false;
  if (typeof frame.streamId !== 'string' || frame.streamId.length === 0) return false;
  if (typeof frame.endpoint !== 'string' || !/^(?:\$events|[A-Za-z0-9_$.-]+\/[A-Za-z0-9_$.-]+)$/.test(frame.endpoint)) return false;
  if (!isPlainObject(frame.payload)) return false;
  const payloadKeys = Object.keys(frame.payload);
  if (payloadKeys.length !== 1 || payloadKeys[0] !== 'args' || !isPlainObject(frame.payload.args)) return false;
  if (!argsMatch(frame.endpoint, frame.payload.args)) return false;
  return true;
}

function isExactMessage(frame, expectedKeys) {
  if (!isPlainObject(frame)) return false;
  const keys = Object.keys(frame).sort();
  if (keys.join(',') !== [...expectedKeys].sort().join(',')) return false;
  return typeof frame.streamId === 'string' && frame.streamId.length > 0;
}

function handleSocket(socket, initial) {
  let buffer = Buffer.from(initial ?? Buffer.alloc(0));
  const activeStreams = new Set();
  let missedPings = 0;
  let closed = false;

  const stop = () => {
    if (closed) return;
    closed = true;
    clearInterval(pingTimer);
  };
  const sendClose = (code) => {
    try { socket.write(closeFrame(code)); } catch { /* socket already gone */ }
    stop();
    socket.end();
  };
  const pingTimer = setInterval(() => {
    if (closed) return;
    if (missedPings >= MISSED_PING_LIMIT) {
      stop();
      socket.destroy();
      return;
    }
    missedPings += 1;
    socket.write(serverFrame(0x9, Buffer.alloc(0)));
  }, PING_INTERVAL_MS);

  socket.on('close', stop);
  socket.on('error', stop);
  socket.on('end', stop);

  const pump = () => {
    for (;;) {
      if (closed) return;
      if (buffer.length < 2) return;
      const opcode = buffer[0] & 0x0f;
      const masked = (buffer[1] & 0x80) !== 0;
      let length = buffer[1] & 0x7f;
      let offset = 2;
      if (length === 126) {
        if (buffer.length < 4) return;
        length = buffer.readUInt16BE(2);
        offset = 4;
      } else if (length === 127) {
        if (buffer.length < 10) return;
        length = Number(buffer.readBigUInt64BE(2));
        offset = 10;
      }
      const maskOffset = offset;
      if (masked) offset += 4;
      if (buffer.length < offset + length) return;

      const payload = Buffer.from(buffer.subarray(offset, offset + length));
      if (masked) {
        const mask = buffer.subarray(maskOffset, maskOffset + 4);
        for (let i = 0; i < payload.length; i += 1) payload[i] ^= mask[i % 4];
      }
      buffer = buffer.subarray(offset + length);

      // 客户端发出的帧必须加掩码（RFC 6455）。
      if (!masked) { sendClose(1002); return; }
      if (opcode === 0x8) { stop(); socket.end(); return; }
      if (opcode === 0x9) { socket.write(serverFrame(0xA, payload)); continue; }
      if (opcode === 0xA) { missedPings = 0; continue; }
      if (opcode === 0x2) { sendClose(1003); return; }
      if (opcode !== 0x1) continue;

      let frame;
      try { frame = JSON.parse(payload.toString('utf8')); } catch {
        sendClose(1008);
        return;
      }
      if (!isPlainObject(frame) || typeof frame.type !== 'string') { sendClose(1008); return; }

      if (frame.type === 'open') {
        if (!validateOpen(frame, frame.streamId)) { sendClose(1008); return; }
        if (activeStreams.has(frame.streamId)) { sendClose(1008); return; }
        activeStreams.add(frame.streamId);
        socket.write(serverFrame(0x1, Buffer.from(JSON.stringify({
          type: 'item', streamId: frame.streamId, value: { baseline: true, endpoint: frame.endpoint },
        }))));
        socket.write(serverFrame(0x1, Buffer.from(JSON.stringify({ type: 'end', streamId: frame.streamId }))));
        activeStreams.delete(frame.streamId);
      } else if (frame.type === 'end' || frame.type === 'cancel') {
        if (!isExactMessage(frame, ['type', 'streamId'])) { sendClose(1008); return; }
        activeStreams.delete(frame.streamId);
      } else if (frame.type === 'item') {
        if (!isPlainObject(frame) || typeof frame.streamId !== 'string' || frame.streamId.length === 0) { sendClose(1008); return; }
        const keys = Object.keys(frame).sort();
        if (keys.join(',') !== ['streamId', 'type', 'value'].join(',')
          && keys.join(',') !== ['streamId', 'type'].join(',')) { sendClose(1008); return; }
        // 上行 item 对 fake 没有业务用途，忽略。
      } else {
        sendClose(1008);
      }
    }
  };

  pump();
  socket.on('data', (chunk) => { buffer = Buffer.concat([buffer, chunk]); pump(); });
}

server.on('upgrade', (req, socket, head) => {
  const fence = requestFence(req);
  if (!fence.ok) {
    socket.write(`HTTP/1.1 ${fence.status} Forbidden\r\n\r\n`);
    socket.destroy();
    return;
  }
  if (!cookieOk(req, fence.authority)) {
    socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
    socket.destroy();
    return;
  }
  const url = new URL(req.url ?? '/', 'http://127.0.0.1');
  if (url.pathname !== '/api/remote.mux') {
    socket.write('HTTP/1.1 404 Not Found\r\n\r\n');
    socket.destroy();
    return;
  }
  if (typeof req.headers['sec-websocket-key'] !== 'string') {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return;
  }
  const accept = createHash('sha1')
    .update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
    .digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\n' +
    'Upgrade: websocket\r\n' +
    'Connection: Upgrade\r\n' +
    `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
  );
  handleSocket(socket, head);
});

server.listen(port, '127.0.0.1', () => console.error('fake dsh listening on 127.0.0.1:' + port));
