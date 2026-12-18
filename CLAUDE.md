# Claude Code Guidance

`AGENTS.md` is the canonical repository guide for every coding agent, including
Claude Code. Read it before acting. This file must not restate or shadow those
rules; when the two disagree, `AGENTS.md` wins.

@AGENTS.md

## Claude Code Notes

- Project skills live in the canonical `.agents/skills/` tree and are exposed to
  Claude Code through the `.claude/skills` symlink. `.claude/CLAUDE.md` registers
  the graphify skill.
- No executable hooks are configured. Use the plain role names from `AGENTS.md`
  (`architect`, `developer`, `reviewer`, `integrator`) in the documented
  sequence; do not invent specialist names or automatic delegation.
- Project rules override imported skill examples. Follow [SECURITY.md](SECURITY.md)
  and work under the user's authorization.
