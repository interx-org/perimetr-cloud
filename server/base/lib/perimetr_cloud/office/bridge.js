'use strict';
// Loaded before the editor server on macOS, see sandbox_mac.ex. Two unix sockets
// take the place of its loopback ports, which every user of the computer can reach.
const fs = require('node:fs');
const net = require('node:net');
const {PERIMETR_ENGINE: engine, PERIMETR_GATEWAY: gateway} = process.env;

const listen = net.Server.prototype.listen;
net.Server.prototype.listen = function (...args) {
  const done = args.find(x => typeof x === 'function');
  return listen.call(this, {path: engine}, ...(done ? [done] : []));
};

const connect = net.Socket.prototype.connect;
net.Socket.prototype.connect = function (...args) {
  const [options, done] = Array.isArray(args[0])
    ? args[0]
    : [args[0], args.find(x => typeof x === 'function')];
  if (options && typeof options === 'object' && Number(options.port) === 8099 &&
      ['127.0.0.1', 'localhost'].includes(options.host))
    return connect.call(this, {path: gateway}, ...(typeof done === 'function' ? [done] : []));
  return connect.apply(this, args);
};

// When the service was killed nobody else ends the editor. The sandbox lets the
// signal reach only our own processes.
const parent = process.ppid;
setInterval(() => {
  if (process.ppid === parent) return;
  try { process.kill(0, 'SIGKILL'); } catch {}
  process.exit(1);
}, 500).unref();

fs.writeSync(1, 'perimetr-editor\n');
