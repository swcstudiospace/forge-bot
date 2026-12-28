// Origin: wanda
// The task creator's API: KanbanOS or the Space leaves tasks for Claude Duet here and reads the
// reports. It has its own token, which gives nothing else, and without TASK_TOKEN there is none.
import express from 'express';
import { addressLock, sameSecret } from './auth.mjs';

// What a bridge's refusal is over HTTP; anything else means the bridge could not serve.
const HTTP_STATUS = Object.freeze({ invalid: 400, not_found: 404, refused: 409 });

function send(res, answer, status = 200) {
  if (answer.ok) return res.status(status).json(answer.content);
  return res.status(HTTP_STATUS[answer.status] ?? 503).json({ error: answer.content });
}

export function tasksRouter(config, { bridge, log }) {
  const addresses = addressLock(Date.now);
  const router = express.Router();

  router.use('/tasks', (req, res, next) => {
    res.set('Cache-Control', 'no-store');
    if (!config.taskToken) return res.status(404).json({ error: 'not found' });
    if (addresses.locked(req.ip)) {
      return res.status(429).set('Retry-After', '900').json({ error: 'too many wrong tries' });
    }
    const given = /^Bearer (.+)$/.exec(req.headers.authorization ?? '')?.[1];
    if (!given || !sameSecret(given, config.taskToken)) {
      addresses.fail(req.ip);
      log(`[tasks] wrong token ${req.ip}`);
      return res.status(401).set('WWW-Authenticate', 'Bearer').json({ error: 'wrong token' });
    }
    return next();
  });

  router.post('/tasks', express.json({ limit: '128kb' }), async (req, res) => {
    if (typeof req.body !== 'object' || req.body === null || Array.isArray(req.body)) {
      return res.status(400).json({ error: 'send a JSON object with title and instructions' });
    }
    const { title, instructions, source } = req.body;
    return send(res, await bridge.taskCreate({ title, instructions, source }), 201);
  });
  router.get('/tasks', async (_req, res) => send(res, await bridge.taskList()));
  router.get('/tasks/:id', async (req, res) => send(res, await bridge.taskGet(req.params.id)));

  return router;
}
