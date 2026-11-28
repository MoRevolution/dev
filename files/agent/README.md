# Agent files

These files capture how I like agents to write code and prose. They are deliberately harness-agnostic, so the same baseline can travel between tools.

- `baseline.instructions.md` covers code taste and how to talk to me. It is meant to be always on.
- `python.instructions.md` holds Python defaults and only needs to load for `.py` files.
- `writing-style/` wraps the full guide to my writing voice. The guide under `references/` is the canonical copy.
- `git-writing/` covers commit messages and PR descriptions, with PR bodies I wrote or approved under `references/`.
- `entire/` covers local Entire CLI session checkpoints, `entire why`, and token diagnostics, with evaluation notes under `references/`.
- `CLAUDE.md` is Claude Code's entry point; it imports the baseline and the Python defaults.

## Where they go

`config.toml` wires them up for VS Code Copilot (instructions in the user prompts folder, skills in `~/.copilot/skills/`) and Claude Code (`~/.claude/CLAUDE.md`, skills in `~/.claude/skills/`). Each is a symlink back to this folder, so editing any live copy edits these files.

For another harness, put the baseline wherever it reads global instructions and the skill folders wherever it reads skills. Strip the YAML frontmatter if the harness doesn't understand it, and check its current docs before assuming a path (these conventions move).
