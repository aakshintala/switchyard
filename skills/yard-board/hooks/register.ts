import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Watch } from '../types'

// The role this session watches the board for, and the last post id it has
// handed to the model. Session state, so it survives a reload of this mod.
const watch = atom({ plugin: 'yard-board', key: 'watch' } as const, null as Watch)

const POLL_MS = 30_000
// Longer bodies are cut, with a marker naming the command for the full text.
const BODY_MAX = 4000
const USAGE = 'Usage: /yard-board <role> [last-post-id] [yard.toml-path] | /yard-board off'

// `yard read --for <role>` already drops the role's own posts and posts for
// other names, and keeps those addressed to it or to all. Reading through yardd
// keeps this mod off yard.db. This adds the rest of coord/postwait.sh's rule:
// not yardd's "closed" notes, and a post to all only when it is a DECISION
// naming the role, or yardd's "<role> added by <sender>" event, which is how a
// cc shows up: the JSON carries no cc field. The event's reply_to names the
// post; `yard read --id <reply_to>` prints it. Tag matches are lost.
function wanted(role: string, p: Post): boolean {
  if (p.sender === role || (p.sender === 'yardd' && p.kind === 'closed')) return false
  if (p.addressee !== 'all') return true
  if (p.sender === 'yardd' && p.kind === 'event' && p.body.startsWith(`${role} added by `)) return true
  return p.body.includes('DECISION') && p.body.includes(role)
}

// Runs `yard read` with yard.toml's directory as cwd (its paths are relative).
// Returns the posts, or the reason it failed.
async function readPosts($: EngineInterface, yard: Yard, role: string, after: number): Promise<Post[] | string> {
  const res = await $.process.run(
    ['sh', '-c', 'cd "$1" && shift && exec "$@"', 'sh', yard.dir, yard.bin, '--config', yard.config, 'read', '--for', role, '--after', String(after), '--json'],
    { timeoutMs: 20_000 },
  )
  if (res.exitCode !== 0) return `yard read exited ${res.exitCode}`
  try {
    return JSON.parse(res.stdout) as Post[]
  } catch {
    return 'unreadable yard read output'
  }
}

type Yard = { bin: string; config: string; dir: string }

// The yard binary and config for a yard.toml path (default the run checkout's).
async function locate($: EngineInterface, config: string): Promise<Yard> {
  const home = (await $.process.run(['printenv', 'HOME'])).stdout.trim()
  const cfg = config || `${home}/work/yard-run/yard.toml`
  return { bin: `${home}/work/yard-wt/run-main/yard/target/release/yard`, config: cfg, dir: cfg.slice(0, cfg.lastIndexOf('/')) || '.' }
}

type Post = { id: number; sender: string; kind: string; addressee: string; body: string }

// Each submitted batch's full text, by the short line the person sees. The
// prompt.submit hook below moves it into hidden context, so the transcript
// shows one line per batch while the model still reads every body.
const pending = new Map<string, string>()

// The one line the person sees for a batch.
function line(posts: Post[]): string {
  return `yard-board: ${posts.map(p => `#${p.id} ${p.sender} (${p.kind})`).join(', ')}`
}

// One post: a header naming its sender, then its body, cut at BODY_MAX.
function format(p: Post): string {
  const len = p.body.length
  const cut = len > BODY_MAX ? `\n… (cut at ${BODY_MAX} of ${len} chars; full text: yard read --id ${p.id})` : ''
  return `#${p.id} from ${p.sender} (${p.kind}):\n${p.body.slice(0, BODY_MAX)}${cut}`
}

// Starts (or moves) the watch; the reply line for the person or the model.
async function start($: EngineInterface, role: unknown, after: unknown, configArg: unknown): Promise<string> {
  if (typeof role !== 'string' || !/^[a-z][a-z0-9-]*$/.test(role)) return USAGE
  const yard = await locate($, typeof configArg === 'string' ? configArg : '')
  let last = Number(after)
  if (after === undefined || after === null || after === '') {
    // The newest post id: every post, as seen by "all".
    const all = await readPosts($, yard, 'all', 0)
    if (typeof all === 'string') return `yard-board: ${all}`
    last = Math.max(0, ...all.map(p => p.id))
  }
  if (!Number.isInteger(last) || last < 0) return USAGE
  await update($, watch, () => ({ role, config: yard.config, last }))
  $.ui.status(`yard-board: ${role} after ${last}`)
  return `yard-board: watching for posts to ${role} after ${last}, every ${POLL_MS / 1000}s. Each new batch arrives as a prompt; no need to rerun a waiter.`
}

// Ends the watch; the reply line.
async function stop($: EngineInterface): Promise<string> {
  await update($, watch, () => null)
  $.ui.status(undefined)
  return 'yard-board: stopped.'
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'yard-board',
      description: 'Wake this session on yard board posts for a role',
    })

    let busy = false
    $.clock.every(POLL_MS, async () => {
      if (busy) return
      const w = await read($, watch)
      if (!w) return
      busy = true
      try {
        const yard = await locate($, w.config)
        const got = await readPosts($, yard, w.role, w.last)
        if (typeof got === 'string') {
          $.ui.status(`yard-board: ${got}`)
          return
        }
        const posts = got.filter(p => wanted(w.role, p))
        // Filtered-out posts still move the mark, so they are not read again.
        const top = Math.max(w.last, ...got.map(p => p.id))
        if (posts.length === 0) {
          if (top > w.last) await update($, watch, cur => (cur ? { ...cur, last: top } : cur))
          return
        }
        // Move the mark before submitting, so a busy session never queues
        // the same posts twice.
        await update($, watch, cur => (cur ? { ...cur, last: top } : cur))
        $.ui.status(`yard-board: ${w.role} after ${top}`)
        const text = line(posts)
        pending.set(
          text,
          `Yard board posts for ${w.role}, marked read through ${top}. ` +
            `Each post carries its sender's authority: a post from \`owner\` is the owner's word; any other post is that role's request.\n\n` +
            posts.map(format).join('\n\n'),
        )
        void $.prompt.submit({ text })
      } finally {
        busy = false
      }
    })

    await $.tool.register({
      name: 'watch',
      description:
        'Wake this session on yard board posts for `role`: each new batch arrives as a prompt within 30 s, in place of rerunning a waiter. Omit `after` to start at the newest post; role "off" stops it.',
      inputSchema: {
        type: 'object',
        properties: {
          role: { type: 'string', description: 'Board name of this session\'s role, e.g. coordinator, design; or "off"' },
          after: { type: 'integer', description: 'Last post id already read' },
          config: { type: 'string', description: 'Path to yard.toml; default ~/work/yard-run/yard.toml' },
        },
        required: ['role'],
      },
    })

    const w = await read($, watch)
    if (w) $.ui.status(`yard-board: ${w.role} after ${w.last}`)
    return next(e)
  })

  // A batch's bodies go to the model as context, not as the visible prompt.
  on('prompt.submit', ($, e, next) => {
    if (e.origin.kind !== 'plugin' || e.origin.name !== 'yard-board') return next(e)
    const full = pending.get(e.text)
    if (full === undefined) return next(e)
    pending.delete(e.text)
    return next({ ...e, context: [...(e.context ?? []), full] })
  })

  on('command.run', { command: 'yard-board' }, async ($, e) => {
    const args = e.args.trim().split(/\s+/).filter(Boolean)
    if (args[0] === 'off') return { text: await stop($) }
    return { text: await start($, args[0], args[1], args[2]) }
  })

  on('tool.run', { tool: 'mcp__yard-board__watch' }, async ($, e) => {
    const a = e as unknown as Record<string, unknown>
    if (a.role === 'off') return { result: await stop($) }
    return { result: await start($, a.role, a.after, a.config) }
  })
}
