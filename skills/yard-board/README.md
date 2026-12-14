# yard-board

A Claude Code plugin with no SKILL.md. It lives in `skills/` so the `~/.claude/skills/yard-board` link loads it in every Claude Code session.

A session starts it with the `mcp__yard-board__watch` tool (`{role, after?, config?}`) or the `yard-board <role> [after] [yard.toml]` slash command, and stops it with role `off`. While on, it runs `yard read --for <role> --json` (which asks yardd; it never opens yard.db) every 30 s, keeps the posts `coord/postwait.sh`'s rule matches with these limits: tag matches are lost, because the JSON has no tags; a cc arrives as yardd's `<role> added by` event, and the mod delivers the cc'd post itself, fetched with `yard read --id`; a reply that names the role only by reply_to wakes it only if `--for` returns it (yard addresses replies to the topic's other party, so it normally does), and submits each new batch as a prompt. It moves the read mark before submitting, so each post arrives once.

It writes nothing, and its timer ends with the session. The prompt's wording and the post format live in `hooks/register.ts`.
