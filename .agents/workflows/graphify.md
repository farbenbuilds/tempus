---
name: graphify
description: Refresh and query the local tempus knowledge graph
---

# Workflow: graphify

Follow the local `.agents/skills/graphify/SKILL.md` skill. Install the CLI
locally with `uv tool install graphifyy` if it is missing. Never dispatch
subagents or upload the corpus.

- Refresh the graph with `graphify update .`, which uses the local AST-only
  path and the docs-only Markdown quick-scan. If no path argument is given, use
  `.` (current directory).
- Query focused questions with `graphify query "<question>"` before broad grep
  or source reads. Use `graphify path`, `graphify explain`, and
  `graphify section` for relationships, concepts, and Markdown sections.
- `graphify-out/` is generated and gitignored; do not edit or commit it.
