# Project Context

Dotfiles + cross-platform dev environment setup, written in Nushell.

## Structure

- `setup.nu` — main setup script. Installs packages, symlinks config files, generates shell init files, runs post-install steps, and reports all of that with `status`. Supports `--dry-run` and `--personal` flags.
- `box.nu` — `dev box` (always-on Orca server on Ubuntu) and `dev worker-access`. `setup.nu` sources it. Each step has a `done` check that also decides whether running it worked.
- `config.toml` — declarative manifest: packages, file links (source → per-platform destination), path shortcuts, post-install steps.
- `files/` — config files that get symlinked into place:
  - `starship.toml` — Starship prompt theme
  - `env.nu` — Nushell environment config (PATH, fnm)
  - `config.nu` — Nushell shell config (aliases, custom commands, sources starship.nu/zoxide.nu)
  - `aerospace.toml` — AeroSpace tiling WM config (macOS only)
  - `box/` — units, firewall and the `worker` command that `dev box` installs
  - `agent/` — agent instructions and skills (see `files/agent/README.md`)
  - `.gitconfig`, `Media Keys.ahk`, wallpapers, etc.

## Platforms

- **Windows**: winget, Nushell config in `~/AppData/Roaming/nushell/`, symlinks via `mklink` (needs Developer Mode)
- **macOS**: brew, Nushell config in `~/Library/Application Support/nushell/`, AeroSpace for tiling
- **WSL**: brew, Nushell config in `~/.config/nushell/`

## config.toml conventions

- A package installs wherever it has an id: `windows` (winget), `brew` (macOS + WSL), or `macos` / `wsl` for one platform. Table names under `[packages]` are only grouping, except `personal` (needs `--personal`).
- File destinations are a path, a `{platform = path}` record (`unix` = macOS + WSL), or a list of those. `{name}` expands from `[paths]`; `{nu}` is `$nu.default-config-dir`.
- A file or a whole directory can be linked. Anything already at a destination is moved to `~/.dev-backup/<timestamp>/` first.
- `--config` can point at another config. Its file sources and post-install steps are relative to that config's folder.
- Post-install steps are a command string or `{ run, unless, ask }`. `unless` is a nu snippet; the step is skipped when it exits 0 without printing `false`. `ask` is a yes/no question asked before the step runs (no terminal counts as no).

## Key patterns

- Platform detection: `$nu.os-info.name` + `/proc/version` check for WSL
- Package manager: winget (Windows), brew (macOS/WSL), apt (fallback)
- Installed packages are listed once per run, not per package
- External commands that exit non-zero abort the script, so plain calls are enough unless you want to keep going (then use `| complete`)
- Nushell idioms: `| complete` to capture exit code/stdout/stderr, `char cr` for line-overwriting progress, `fill -w N` for padding
- Mutable variables can't be captured in try/catch — use `let ok = try { ...; true } catch { false }` pattern
- `else if` must be on the same line as `}`
