const http = require("http");
const net = require("net");
const fs = require("fs");
const path = require("path");

const DEFAULT_PORT = 27890;
const BIND_HOST = "127.0.0.1";
const DEFAULT_CONNECT_TIMEOUT_MS = 10000;
const DEFAULT_MAX_ACTIVE = 64;
const LOG_MAX_BYTES = 65536;

function exitLogPath() {
  const fromEnv = process.env.FORWARD_PROXY_EXIT_LOG;
  if (fromEnv) return fromEnv;
  const base = process.env.LOCALAPPDATA || process.env.TEMP || "";
  if (!base) return "";
  return path.join(base, "win-forward-proxy-exit.log");
}

function appendLimited(file, line) {
  if (!file) return;
  try {
    if (fs.existsSync(file) && fs.statSync(file).size > LOG_MAX_BYTES) {
      const prev = fs.readFileSync(file, "utf8").slice(-Math.floor(LOG_MAX_BYTES / 2));
      fs.writeFileSync(file, prev);
    }
    fs.appendFileSync(file, line);
  } catch (_) {}
}

function writeRecord(file, event, extra) {
  const rec = Object.assign({ ts: new Date().toISOString(), event: String(event).slice(0, 40) }, extra || {});
  appendLimited(file, JSON.stringify(rec) + "\n");
}

function parseConnectTarget(raw) {
  const url = String(raw || "");
  if (url.startsWith("[")) {
    const end = url.indexOf("]");
    if (end > 1) {
      return { host: url.slice(1, end), port: Number(url.slice(end + 2)) || 443 };
    }
  }
  const idx = url.lastIndexOf(":");
  if (idx <= 0) return { host: url, port: 443 };
  return { host: url.slice(0, idx), port: Number(url.slice(idx + 1)) || 443 };
}

function destroySocket(socket) {
  if (!socket || socket.destroyed) return;
  try { socket.destroy(); } catch (_) {}
}

function createForwardProxy(options) {
  const opts = options || {};
  const connectTimeoutMs = Number(opts.connectTimeoutMs || DEFAULT_CONNECT_TIMEOUT_MS);
  const maxActive = Number(opts.maxActive || DEFAULT_MAX_ACTIVE);
  const connectImpl = opts.connectImpl || function (port, host) {
    return net.connect({ port: port, host: host });
  };
  const logFile = opts.exitLogPath == null ? exitLogPath() : opts.exitLogPath;
  let active = 0;
  let closing = false;

  function release(state) {
    if (state.released) return;
    state.released = true;
    if (state.timer) clearTimeout(state.timer);
    active = Math.max(0, active - 1);
  }

  function failPair(state, clientSocket, serverSocket, status) {
    if (state.finished) return;
    state.finished = true;
    if (status && clientSocket && !clientSocket.destroyed && !state.established) {
      try {
        clientSocket.write("HTTP/1.1 " + status + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
      } catch (_) {}
    }
    if (clientSocket) {
      try { clientSocket.unpipe(); } catch (_) {}
    }
    if (serverSocket) {
      try { serverSocket.unpipe(); } catch (_) {}
    }
    destroySocket(serverSocket);
    destroySocket(clientSocket);
    release(state);
  }

  function rejectBusy(clientSocket) {
    try {
      clientSocket.write("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    } catch (_) {}
    destroySocket(clientSocket);
  }

  const server = http.createServer((req, res) => {
    const pathOnly = String(req.url || "").split("?")[0];
    if (req.method === "GET" && (pathOnly === "/health" || pathOnly === "/health/")) {
      res.writeHead(200, {
        "content-type": "application/json",
        "cache-control": "no-store",
        "connection": "close"
      });
      res.end(JSON.stringify({ ok: true, active: active, limit: maxActive }));
      return;
    }
    res.writeHead(400, { "content-length": "0", "connection": "close" });
    res.end();
  });

  server.on("connect", (req, clientSocket, head) => {
    if (closing || active >= maxActive) {
      rejectBusy(clientSocket);
      return;
    }
    const target = parseConnectTarget(req.url);
    const state = { released: false, finished: false, established: false, timer: null };
    active += 1;
    let serverSocket = null;
    try {
      serverSocket = connectImpl(target.port, target.host);
    } catch (_) {
      failPair(state, clientSocket, null, "502 Bad Gateway");
      return;
    }
    state.timer = setTimeout(function () {
      if (!state.established) failPair(state, clientSocket, serverSocket, "504 Gateway Timeout");
    }, connectTimeoutMs);

    function done(status) {
      failPair(state, clientSocket, serverSocket, status);
    }

    const early = [];
    function onEarly(chunk) { early.push(chunk); }
    clientSocket.on("data", onEarly);
    clientSocket.on("error", function () { done(); });
    clientSocket.on("close", function () { done(); });
    clientSocket.on("end", function () { if (!state.established) done(); });
    clientSocket.resume();
    if (clientSocket.destroyed) done();

    serverSocket.on("connect", function () {
      if (state.finished) {
        destroySocket(serverSocket);
        return;
      }
      state.established = true;
      if (state.timer) clearTimeout(state.timer);
      clientSocket.pause();
      clientSocket.removeListener("data", onEarly);
      try { serverSocket.setTimeout(0); } catch (_) {}
      try {
        clientSocket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
        if (head && head.length) serverSocket.write(head);
        for (let i = 0; i < early.length; i += 1) serverSocket.write(early[i]);
      } catch (_) {
        done();
        return;
      }
      serverSocket.pipe(clientSocket);
      clientSocket.pipe(serverSocket);
    });
    serverSocket.on("timeout", function () {
      if (!state.established) done("504 Gateway Timeout");
    });
    serverSocket.on("error", function () { done("502 Bad Gateway"); });
    serverSocket.on("close", function () { done(); });
  });

  function noteExit(reason, code) {
    writeRecord(logFile, "exit", {
      reason: String(reason).slice(0, 40),
      code: code == null ? null : Number(code),
      active: active
    });
  }

  return {
    server: server,
    getActive: function () { return active; },
    noteExit: noteExit,
    close: function (cb) {
      closing = true;
      server.close(cb);
    }
  };
}

function listen(proxy, port, logFile) {
  proxy.server.on("error", function (err) {
    const reason = err && err.code === "EADDRINUSE" ? "listen-in-use" : "listen-error";
    proxy.noteExit(reason, 1);
    process.exit(1);
  });
  proxy.server.listen(port, BIND_HOST, function () {
    writeRecord(logFile, "start", { port: port, active: 0 });
  });
}

if (require.main === module) {
  const port = Number(process.env.FORWARD_PROXY_PORT || DEFAULT_PORT);
  const logFile = exitLogPath();
  const proxy = createForwardProxy({
    connectTimeoutMs: Number(process.env.FORWARD_PROXY_CONNECT_TIMEOUT_MS || DEFAULT_CONNECT_TIMEOUT_MS),
    maxActive: Number(process.env.FORWARD_PROXY_MAX_ACTIVE || DEFAULT_MAX_ACTIVE),
    exitLogPath: logFile
  });
  let noted = false;
  function finish(reason, code) {
    if (noted) return;
    noted = true;
    proxy.noteExit(reason, code);
  }
  process.on("exit", function (code) { finish("exit", code); });
  process.on("SIGTERM", function () { finish("SIGTERM", 0); process.exit(0); });
  process.on("SIGINT", function () { finish("SIGINT", 0); process.exit(0); });
  process.on("uncaughtException", function () { finish("uncaught", 1); process.exit(1); });
  listen(proxy, port, logFile);
}

module.exports = { createForwardProxy, parseConnectTarget, BIND_HOST };
