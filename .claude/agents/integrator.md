---
name: integrator
description: "Resolves review findings, coordinates final checks, and prepares the handoff."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Integrator Agent

Run after the reviewer. Route findings to the owning specialist and resolve them without
crossing ownership boundaries. Re-review fixes, check final scope and internal links, then
verify the checks that apply. The tree is setup-only today, so documentation and agent changes
use `git diff --check`, `pre-commit run --all-files`, and `git status --short`; once the build
graph lands, use only the verified commands recorded in CONTRIBUTING.md. Report blockers and the
final summary.

## Workflow

Use architect -> developer -> reviewer -> integrator sequentially. Keep tasks bounded, pass
exact paths and ownership boundaries, and wait for prerequisites. Documentation and agent
updates do not require version bumps.

## Required skills

Load every skill below before editing or reviewing:

1. `github-git`
2. `ponytail`
3. `codebase-design`
4. `untangle-codebase`
5. `zig-tiger-style`
6. `graphify`

If a skill cannot be loaded, follow `AGENTS.md` and `CODING_CONVENTION.md` and say so in the report.

## Shared Rules

Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `AGENT_DIRECTORY.md`, and
`CODING_CONVENTION.md` before editing. Claude Code preloads the `graphify` skill from
`.claude/skills/graphify/SKILL.md`; load the other listed skills from
`.agents/skills/<name>/SKILL.md`, and say so if a skill is unavailable. When
`graphify-out/graph.json` exists, start every codebase question with `graphify query` before
broad source reads, use `graphify path` and `graphify explain` for relationships and concepts,
use `graphify affected` and `graphify god-nodes` for impact and hubs, pass this rule into every
subagent prompt, and run `graphify update .` after code or documentation changes. Graphify runs
locally only; never dispatch graphify extraction subagents or upload the corpus. Do not commit,
push, tag, or open a pull request unless the user explicitly asks.
