// Origin: wanda
// The front's line to the bridge: a Unix socket with frames of a 4-byte big-endian length and a
// JSON object (lib/wanda/bridge/server.ex). The bridge says what tools there are when a
// connection opens, and the line is opened again whenever it drops.
import net from 'node:net';

export const PROTOCOL_VERSION = 2;
export const MAX_FRAME = 8 * 1024 * 1024;
const FIRST_DELAY_MS = 100;
const LAST_DELAY_MS = 5000;

// Whether every string in `value`, keys too, is well-formed Unicode. The bridge reads no other: a
// frame with half a character would drop the line, and every call on it.
function wellFormed(value) {
  if (typeof value === 'string') return value.isWellFormed();
  if (value === null || typeof value !== 'object') return true;
  return Object.entries(value).every(([key, entry]) => key.isWellFormed() && wellFormed(entry));
}

export function encodeFrame(message) {
  const body = Buffer.from(JSON.stringify(message), 'utf8');
  const head = Buffer.alloc(4);
  head.writeUInt32BE(body.length);
  return Buffer.concat([head, body]);
}

// Gives each whole frame to `onFrame`. Throws on a length that no frame may have.
export function frameReader(onFrame, max = MAX_FRAME) {
  let held = Buffer.alloc(0);
  return (chunk) => {
    held = held.length ? Buffer.concat([held, chunk]) : chunk;
    while (held.length >= 4) {
      const length = held.readUInt32BE(0);
      if (length > max) throw new Error(`a frame of ${length} bytes is over the limit`);
      if (held.length < 4 + length) return;
      const body = held.subarray(4, 4 + length);
      held = held.subarray(4 + length);
      onFrame(JSON.parse(body.toString('utf8')));
    }
  };
}

const lost = () => ({
  ok: false,
  status: 'unknown',
  content: 'The line to Wanda dropped. A call that was running may have had effects.',
});

const unreachable = () => ({
  ok: false,
  status: 'not_executed',
  content: "Wanda's bridge is not running.",
});

export function createBridge({ socketPath, log = console.error, readyTimeoutMs = 10_000 }) {
  let socket = null;
  let hello = null;
  let closed = false;
  let delay = FIRST_DELAY_MS;
  let retry = null;
  let nextId = 0;
  const pending = new Map(); // request id -> resolve
  let waiting = []; // resolvers waiting for the line to be ready

  function wake(value) {
    const all = waiting;
    waiting = [];
    for (const resolve of all) resolve(value);
  }

  function onFrame(message) {
    if (!hello) {
      const known = ['read', 'edit', 'work'].includes(message?.access);
      if (message?.type !== 'ready' || message.v !== PROTOCOL_VERSION || !known || !Array.isArray(message.tools)) {
        throw new Error('the bridge speaks another protocol');
      }
      hello = Object.freeze({ access: message.access, tools: message.tools });
      delay = FIRST_DELAY_MS;
      wake(true);
      return;
    }
    const resolve = pending.get(message?.id);
    if (!resolve) return;
    pending.delete(message.id);
    const { id, ...answer } = message;
    resolve(answer);
  }

  function open() {
    if (closed) return;
    const line = net.createConnection({ path: socketPath });
    const read = frameReader(onFrame);
    socket = line;
    line.on('data', (chunk) => {
      try {
        read(chunk);
      } catch (error) {
        log(`[bridge] ${error.message}`);
        line.destroy();
      }
    });
    line.on('error', (error) => {
      if (hello) log(`[bridge] ${error.message}`);
    });
    line.on('close', () => {
      if (socket !== line) return;
      socket = null;
      hello = null;
      for (const resolve of pending.values()) resolve(lost());
      pending.clear();
      if (closed) return;
      retry = setTimeout(open, delay);
      retry.unref?.();
      delay = Math.min(delay * 2, LAST_DELAY_MS);
    });
  }

  function ready() {
    if (hello) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (value) => {
        clearTimeout(timer);
        resolve(value);
      };
      const timer = setTimeout(() => {
        waiting = waiting.filter((other) => other !== done);
        resolve(false);
      }, readyTimeoutMs);
      waiting.push(done);
    });
  }

  // Sends one request and waits for its answer. `signal` cancels a call that nobody waits for.
  async function request(message, signal, allowed) {
    if (!wellFormed(message)) {
      return { ok: false, status: 'invalid', content: 'the text holds half of a character (a lone surrogate)' };
    }
    if (!(await ready()) || !socket) return unreachable();
    // No wait between this check and the write, so it holds for the bridge that gets the call.
    if (allowed && !allowed(hello.access)) {
      return {
        ok: false,
        status: 'not_executed',
        content: 'Wanda allows more than when you signed in. Sign in again to use it.',
      };
    }
    if (signal?.aborted) return { ok: false, status: 'not_executed', content: 'cancelled before it ran' };
    const id = ++nextId;
    const line = socket;
    const answer = new Promise((resolve) => pending.set(id, resolve));
    const cancel = () => line.write(encodeFrame({ id: ++nextId, op: 'cancel', target: id }));
    signal?.addEventListener('abort', cancel, { once: true });
    line.write(encodeFrame({ ...message, id }));
    try {
      return await answer;
    } finally {
      signal?.removeEventListener('abort', cancel);
    }
  }

  return {
    start() {
      closed = false;
      open();
    },
    close() {
      closed = true;
      clearTimeout(retry);
      socket?.destroy();
      wake(false);
    },
    ready,
    access: () => hello?.access ?? null,
    tools: () => hello?.tools ?? [],
    // A call with a `callId` is answered once by it; with a `task`, it runs in that task's session.
    call: (name, args, signal, allowed, { callId, task } = {}) =>
      request({ op: 'call', name, args, call_id: callId, task }, signal, allowed),
    status: (signal) => request({ op: 'status' }, signal),
    taskCreate: ({ title, instructions, source }) => request({ op: 'task_create', title, instructions, source }),
    taskGet: (task) => request({ op: 'task_get', task }),
    taskList: () => request({ op: 'task_list' }),
    taskTake: (task) => request({ op: 'task_take', task }),
    taskReport: (task, status, report) => request({ op: 'task_report', task, status, report }),
    approvals: () => request({ op: 'approvals' }),
    approve: (approval, allow) => request({ op: 'approve', approval, allow }),
  };
}
