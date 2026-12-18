# Git Commit Message Convention

Adapted from
[Angular's commit convention](https://github.com/conventional-changelog/conventional-changelog).

## Examples

Feature under the `stream` scope:

```text
feat(stream): add bounded accept queue accounting
```

Bug fix under the `loop` scope with an issue link:

```text
fix(loop): defer close callback until pending work settles

Closes #28
```

Performance change with a breaking note:

```text
perf(platform): remove hidden allocation from the poll path

BREAKING CHANGE: Callers now provide the completion storage explicitly.
```

Revert:

```text
revert: feat(stream): add bounded accept queue accounting

This reverts commit 667ecc1654a317a13331b17617d973392f415f02.
```

## Format

A commit message has a header, an optional body, and an optional footer.

```text
<type>(<scope>): <subject>
<BLANK LINE>
<body>
<BLANK LINE>
<footer>
```

The header is mandatory. The scope is optional.

## Type

Use `feat`, `fix`, and `perf` for changelog-worthy changes. Other prefixes are
allowed for non-changelog work: `build`, `ci`, `docs`, `style`, `refactor`, and
`test`. A `BREAKING CHANGE` footer marks a breaking change.

## Scope

Use the area being changed. Examples for tempus: `loop`, `executor`, `stream`,
`fs`, `process`, `platform`, `io_uring`, `tests`, `agents`, `docs`, `repo`.
Keep one scoped concern per commit.

## Subject

- Use the imperative present tense: "change", not "changed" or "changes".
- Do not capitalize the first letter.
- Do not end with a period.
- Keep the subject concise.

## Body

Use the imperative present tense. Explain the motivation and contrast with the
previous behavior. Wrap lines at a readable width.

## Footer

Reference issues with `Closes #123`. Start breaking changes with
`BREAKING CHANGE:` followed by the migration requirement.

See [CONTRIBUTING.md](../CONTRIBUTING.md) for the full contribution workflow.
