import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Watch } from '../types'

// The role this session watches the board for, and the last post id it has
// handed to the model. Session state, so it survives a reload of this mod.
const watch = atom({ plugin: 'yard-board', key: 'watch' } as const, null as Watch)

const POLL_MS = 30_000
// Longer bodies are cut, with a marker naming the command for the full text.
const BODY_MAX = 4000
const USAGE = 'Usage: /yard-board <role> [last-post-id] [db-path] | /yard-board off'

// Posts for `role` after `last`: addressed to it, tagging or cc'ing it,
// replying to one of its posts, or a DECISION to all naming it. Not its own
// posts, nor yardd's "closed" notes. The same rule as coord/postwait.sh.
function query(role: string, last: number): string {
  const r = `'${role}'`
  return (
    `select id, sender, kind, substr(body, 1, ${BODY_MAX}) as body, length(body) as len from posts where id > ${last}` +
    ` and sender != ${r} and not (sender = 'yardd' and kind = 'closed')` +
    ` and (addressee = ${r} or tags like '%${role}%' or cc like '%${role}%'` +
    ` or reply_to in (select id from posts where sender = ${r})` +
    ` or (addressee = 'all' and body like '%DECISION%' and body like '%${role}%'))` +
    ` order by id`
  )
}

type Post = { id: number; sender: string; kind: string; body: string; len: number }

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
  const cut = p.len > BODY_MAX ? `\n… (cut at ${BODY_MAX} of ${p.len} chars; full text: yard read --id ${p.id})` : ''
  return `#${p.id} from ${p.sender} (${p.kind}):\n${p.body}${cut}`
}

// Starts (or moves) the watch; the reply line for the person or the model.
async function start($: EngineInterface, role: unknown, after: unknown, dbArg: unknown): Promise<string> {
  if (typeof role !== 'string' || !/^[a-z][a-z0-9-]*$/.test(role)) return USAGE
  let db = typeof dbArg === 'string' && dbArg ? dbArg : ''
  if (!db) {
    const home = await $.process.run(['printenv', 'HOME'])
    db = `${home.stdout.trim()}/work/yard-run/yard.db`
  }
  let last = Number(after)
  if (after === undefined || after === null || after === '') {
    const top = await $.process.run(['sqlite3', db, 'select coalesce(max(id), 0) from posts'])
    if (top.exitCode !== 0) return `yard-board: cannot read ${db}`
    last = Number(top.stdout.trim())
  }
  if (!Number.isInteger(last) || last < 0) return USAGE
  await update($, watch, () => ({ role, db, last }))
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
        const res = await $.process.run(['sqlite3', '-json', w.db, query(w.role, w.last)], {
          timeoutMs: 20_000,
        })
        if (res.exitCode !== 0) {
          $.ui.status(`yard-board: sqlite3 exited ${res.exitCode}`)
          return
        }
        // sqlite3 -json prints nothing for no rows, else one JSON array.
        const out = res.stdout.trim()
        if (!out) return
        let posts: Post[]
        try {
          posts = JSON.parse(out) as Post[]
        } catch {
          $.ui.status('yard-board: unreadable sqlite3 output')
          return
        }
        if (posts.length === 0) return
        const top = Math.max(w.last, ...posts.map(p => p.id))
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
          db: { type: 'string', description: 'Path to yard.db; default ~/work/yard-run/yard.db' },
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
    return { result: await start($, a.role, a.after, a.db) }
  })
}
