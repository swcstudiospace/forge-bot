// Origin: wanda
// What Claude sees of Wanda's tools. The bridge declares them, so a tool that Wanda gains is
// listed here without a change, and this file grants nothing that the bridge does not. The front
// adds its own tools for the state and the task inbox.
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { covers } from './auth.mjs';

// Above the largest result that the bridge gives (lib/wanda/bridge/executor.ex), so that nothing
// it counted as shown is cut off here.
export const MAX_TEXT = 150_000;
export const STATUS_TOOL = 'wanda_status';

const statusDeclaration = Object.freeze({
  name: STATUS_TOOL,
  description: 'What Wanda lets these tools reach, which session they use and what is running.',
  inputSchema: { type: 'object', properties: {} },
  annotations: { readOnlyHint: true, openWorldHint: false },
});

const taskId = { type: 'string', description: 'The id of the task.' };
const changesTasks = Object.freeze({ readOnlyHint: false, destructiveHint: false, openWorldHint: false });

const taskTools = Object.freeze({
  wanda_tasks: {
    description: 'The tasks that were left for you, newest first, with their status.',
    inputSchema: { type: 'object', properties: {} },
    annotations: { readOnlyHint: true, openWorldHint: false },
    send: (bridge) => bridge.taskList(),
  },
  wanda_task_take: {
    description:
      'Takes a task to work on and gives its instructions. Give its id as `task` on the tool calls that you make for it.',
    inputSchema: { type: 'object', properties: { task: taskId }, required: ['task'] },
    annotations: changesTasks,
    send: (bridge, { task }) => bridge.taskTake(task),
  },
  wanda_task_report: {
    description: 'Finishes a task that you took, as done or failed, with a report that its creator reads.',
    inputSchema: {
      type: 'object',
      properties: {
        task: taskId,
        status: { type: 'string', enum: ['done', 'failed'] },
        report: { type: 'string', description: 'What was done, or why it failed.' },
      },
      required: ['task', 'status', 'report'],
    },
    annotations: changesTasks,
    send: (bridge, { task, status, report }) => bridge.taskReport(task, status, report),
  },
});

// What every tool that the bridge declares also takes. They say how the call is run and are not
// passed to the tool.
const CALL_OPTIONS = Object.freeze({
  call_id: {
    type: 'string',
    description:
      'A new id of your choice for each new call: 1 to 60 letters, digits, _ or -. Only a call sent again with the same id and arguments is not run again, and gives the first answer.',
  },
  task: { type: 'string', description: 'The id of the task that this call is for, after you took it.' },
});

const withCallOptions = (schema) => ({ ...schema, properties: { ...schema.properties, ...CALL_OPTIONS } });

// The hints by which Claude decides what to ask its user about first.
export function annotations(effect) {
  if (effect === 'read') return { readOnlyHint: true, openWorldHint: false };
  return { readOnlyHint: false, destructiveHint: true, openWorldHint: effect !== 'write' };
}

// A result as text: its short fields as JSON, then each text of several lines as it is, which
// costs a model far less than the same text escaped.
export function render(result) {
  const parts = [];
  if (result.notice) parts.push(result.notice);
  if (!result.ok) parts.push(`[${result.status}${result.why ? `: ${result.why}` : ''}]`);
  const content = result.content;
  if (typeof content === 'string') {
    parts.push(content);
  } else if (content && typeof content === 'object' && !Array.isArray(content)) {
    const short = {};
    const long = [];
    for (const [key, value] of Object.entries(content)) {
      if (typeof value === 'string' && (value.includes('\n') || value.length > 200))
        long.push(`--- ${key} ---\n${value}`);
      else short[key] = value;
    }
    parts.push(JSON.stringify(short), ...long);
  } else if (content !== undefined && content !== null) {
    parts.push(JSON.stringify(content));
  }
  const text = parts.join('\n');
  // The cut may fall inside a character of two units, whose half is not sent on.
  return text.length > MAX_TEXT ? `${text.slice(0, MAX_TEXT).toWellFormed()}\n[cut at ${MAX_TEXT} characters]` : text;
}

const reply = (result) => ({ content: [{ type: 'text', text: render(result) }], isError: !result.ok });

// `level` is the access that the caller's sign-in was shown. `run(callId, send)` gives `send` the
// signal that cancels what it sends.
export function registerTools(server, { bridge, run, level }) {
  server.setRequestHandler(ListToolsRequestSchema, async () => {
    if (!(await bridge.ready())) throw new Error("Wanda's bridge is not running.");
    return {
      tools: [
        statusDeclaration,
        ...Object.entries(taskTools).map(([name, { send, ...declaration }]) => ({ name, ...declaration })),
        ...bridge.tools().map((tool) => ({
          name: tool.name,
          description: tool.description,
          inputSchema: withCallOptions(tool.parameters),
          annotations: annotations(tool.class),
        })),
      ],
    };
  });

  server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
    if (params.name === STATUS_TOOL) return reply(await run(undefined, (signal) => bridge.status(signal)));
    const args = params.arguments ?? {};
    if (Object.hasOwn(taskTools, params.name)) return reply(await taskTools[params.name].send(bridge, args));
    const { call_id: callId, task, ...rest } = args;
    const allowed = (current) => covers(level, current);
    return reply(await run(callId, (signal) => bridge.call(params.name, rest, signal, allowed, { callId, task })));
  });
}
