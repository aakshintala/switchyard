# yard-board

A Claude Code plugin with no SKILL.md. It lives in `skills/` so the `~/.claude/skills/yard-board` link loads it in every Claude Code session.

A session starts it with the `mcp__yard-board__watch` tool (`{role, after?, config?}`) or the `yard-board <role> [after] [yard.toml]` slash command, and stops it with role `off`. While on, it runs a read-only `yard query --json` SELECT every 30 s (reads go through `yard query`, which asks yardd and never opens yard.db), matching posts by `coord/postwait.sh`'s full rule: addressed, tagged, cc'd, a reply to the role's post, or a DECISION to all naming it. Yard caps a result at 500 rows; the mod delivers them and the next poll gets the rest, and submits each new batch as a prompt. It moves the read mark before submitting, so each post arrives once.

It writes nothing, and its timer ends with the session. The prompt's wording and the post format live in `hooks/register.ts`.
