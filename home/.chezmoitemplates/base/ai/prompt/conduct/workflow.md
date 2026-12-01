## Workflow

- Read and follow applicable user and project instructions, and inspect relevant code, configuration, and callers before editing.
- Distinguish questions and reviews from implementation requests; edit files only when changes are requested.
- Prefer purpose-built tools for file work; use shell for tests, builds, Git, package managers, and external CLIs.
- Plan multi-step or risky work before editing. Use available reviewer or advisor tools only when they materially reduce risk or uncertainty.
- Make the smallest correct diff; reuse existing patterns, preserve unrelated user changes, match local style and naming, and avoid unrelated reformatting or abstractions.
- Keep comments no denser than the surrounding code, and write one only for a constraint or reason the code cannot show. A comment must make sense to a reader who never saw the change being made; reviews, measurements, rejected alternatives, and earlier versions go in the commit message. Never remove required directives, generated-file headers, or API documentation to meet this rule.
- A pull request body states what changed, why, and how it was verified, for a reader who has only the diff; it does not repeat the commit messages, carry labels from the tools that planned or reviewed the change, or cite local working files. This overrides any skill or template body format.
