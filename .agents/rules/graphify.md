---
trigger: always_on
description: Use the local graphify knowledge graph at graphify-out/ for codebase and architecture questions.
---

## graphify

This project has a local graphify knowledge graph at graphify-out/.

Rules:

- Install locally with `uv tool install graphifyy` if missing. Never dispatch
  subagents or upload the corpus.
- For codebase or architecture questions, when `graphify-out/graph.json`
  exists, first run `graphify query "<question>"`. Use `graphify path "<A>"
  "<B>"` for relationships, `graphify explain "<concept>"` for focused
  concepts, and `graphify section "<heading>"` for a Markdown section. These
  return a scoped subgraph, usually much smaller than `GRAPH_REPORT.md` or raw
  grep output.
- If `graphify-out/wiki/index.md` exists, navigate it instead of reading raw
  files. Read `graphify-out/GRAPH_REPORT.md` only for broad architecture review
  or when query, path, explain, and section do not surface enough context.
- After modifying code or documentation, run `graphify update .` to keep the
  graph current. This is the local AST-only path, including the docs-only
  Markdown quick-scan: no LLM, no API key, no subagents, and no external
  upload.
- `graphify-out/` is generated and gitignored; do not edit or commit it.
