// Origin: wanda
// What Claude sees of Wanda's tools. The bridge declares them, so a tool that Wanda gains is
// listed here without a change, and this file grants nothing that the bridge does not.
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

// Whether every string in `value`, keys too, is well-formed Unicode. The bridge reads no other.
export function wellFormed(value) {
  if (typeof value === 'string') return value.isWellFormed();
  if (value === null || typeof value !== 'object') return true;
  return Object.entries(value).every(([key, entry]) => key.isWellFormed() && wellFormed(entry));
}

// `level` is the access that the caller's sign-in was shown.
export function registerTools(server, { bridge, signal, level }) {
  server.setRequestHandler(ListToolsRequestSchema, async () => {
    if (!(await bridge.ready())) throw new Error("Wanda's bridge is not running.");
    return {
      tools: [
        statusDeclaration,
        ...bridge.tools().map((tool) => ({
          name: tool.name,
          description: tool.description,
          inputSchema: tool.parameters,
          annotations: annotations(tool.class),
        })),
      ],
    };
  });

  server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
    if (params.name === STATUS_TOOL) return reply(await bridge.status(signal));
    const args = params.arguments ?? {};
    if (!wellFormed([params.name, args])) {
      return reply({
        ok: false,
        status: 'not_executed',
        content: 'the arguments hold half of a character (a lone surrogate)',
      });
    }
    return reply(await bridge.call(params.name, args, signal, (current) => covers(level, current)));
  });
}
