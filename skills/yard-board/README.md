# yard-board

A Claude Code plugin, not a skill: it has no SKILL.md. It lives here so `~/.claude/skills/yard-board` links it like the skills, which loads it in every Claude Code session.

It is inert until a session calls `mcp__yard-board__watch` with `{role, after?, db?}`, or the person runs the plugin's `yard-board <role> [after] [db]` slash command. After that, every 30 s it runs one read-only `sqlite3` query on yard.db's posts, using the same rule as yard's `coord/postwait.sh`. A new batch is submitted as a prompt, which starts a turn when the session is idle. The prompt says a post from `owner` is the owner's own (yard accepts those only from the console, behind the passkey), and any other post carries only its sender's authority. Each post arrives under a header naming its sender; a body over 4000 characters is cut, with a marker giving `yard read --id <n>` for the full text. It moves the read mark before submitting, so nothing arrives twice. The slash command with `off`, or the tool with role `off`, stops it.

It writes nothing and starts no process that outlives the session.
