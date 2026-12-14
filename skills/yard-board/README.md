# yard-board

A Claude Code plugin with no SKILL.md. It lives in `skills/` so the `~/.claude/skills/yard-board` link loads it in every Claude Code session.

A session starts it with the `mcp__yard-board__watch` tool (`{role, after?, config?}`) or the `yard-board <role> [after] [yard.toml]` slash command, and stops it with role `off`. While on, it runs `yard read --for <role> --json` (which asks yardd; it never opens yard.db) every 30 s, keeps the posts `coord/postwait.sh`'s rule matches except tag matches, which the JSON lacks (a cc arrives as yardd's `<role> added by` event), and submits each new batch as a prompt. It moves the read mark before submitting, so each post arrives once.

It writes nothing, and its timer ends with the session. The prompt's wording and the post format live in `hooks/register.ts`.
