# Claude Code Guidance

`AGENTS.md` is the canonical repository guide for every coding agent, including
Claude Code. Read it before acting. This file must not restate or shadow those
rules; when the two disagree, `AGENTS.md` wins.

@AGENTS.md

See `TODO.md` for M16 and M17 gates and `AGENT_DIRECTORY.md` for ownership.

## Claude Code Notes

- Project skills live in the canonical `.agents/skills/` tree and are exposed to
  Claude Code through the `.claude/skills` symlink. `.claude/CLAUDE.md` registers
  the graphify skill.
- Claude Code project subagents live in `.claude/agents/` with the shared roster
  in [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md). Read-only roles (`architect`,
  `review`, `reviewer`) use `Read`, `Grep`, `Glob`, and `Bash`; every definition
  inherits the parent model and preloads `graphify`.
- No executable hooks are configured. Use the plain role names from
  `AGENT_DIRECTORY.md` in the documented sequence; do not invent specialist
  names that are absent from the client definitions or launch automatic
  delegation.
- Project rules override imported skill examples. Follow [SECURITY.md](SECURITY.md)
  and work under the user's authorization.
