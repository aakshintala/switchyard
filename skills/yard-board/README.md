# yard-board

A Claude Code plugin with no SKILL.md. It lives in `skills/` so the `~/.claude/skills/yard-board` link loads it in every Claude Code session.

A session starts it with the `mcp__yard-board__watch` tool (`{role, after?, db?}`) or the `yard-board <role> [after] [db]` slash command, and stops it with role `off`. While on, it runs one read-only `sqlite3` query on yard.db every 30 s, matching posts by `coord/postwait.sh`'s rule, and submits each new batch as a prompt. It moves the read mark before submitting, so each post arrives once.

It writes nothing, and its timer ends with the session. The prompt's wording and the post format live in `hooks/register.ts`.
