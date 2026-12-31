# dev

i've had to set up 9 laptops over the past 3 years (4 in the past 5 months as of april 2026, don't ask why), and i'm tired. this is my attempt to semi-automate that and make myself less irritable.

> **note:** i haven't tested this as much on wsl or other linux flavors so feel free to open an issue or a PR

## get nushell first

**windows:** `winget install Nushell.Nushell`, and turn on Developer Mode (Settings > System > For developers) so the setup can make symlinks

**macos / wsl:** install [homebrew](https://brew.sh), then `brew install nushell`

## run the setup

clone this somewhere you're happy to leave it, since all the configs end up pointing back into the repo. then from inside it:

```nushell
nu setup.nu --dry-run    # see what it would do
nu setup.nu              # actually do it
```

on unix it'll ask if you want nushell as your default shell. i always say yes, but you don't have to (the setup runs on nushell either way). restart your terminal once it's done.

## after that, use `dev`

you only need `nu setup.nu` the first time. part of the setup links my shell config (`config.nu` for nushell, `.zshrc` for zsh), and that's where `dev` comes from. it's just `setup.nu` but runnable from anywhere:

```nushell
dev                     # show help
dev status              # see what's installed, linked, and done
dev update              # git pull, add anything new, upgrade everything
dev all                 # rerun the whole setup
dev packages            # install tools
dev files               # symlink configs into place
dev init                # regenerate starship/zoxide init files
dev post-install        # gh auth, fnm lts, default shell, wallpaper
```

`--dry-run` previews anything, and `--personal` pulls in the personal packages too. if you'd rather keep your own shell config, take `config.nu` and `.zshrc` out of `[files]` in `config.toml` and add `alias dev = nu ~/path/to/dev/setup.nu` to yours (you lose the help-by-default thing, but that's about it).

## what gets installed

everything lives in `config.toml`, so swap in your own stuff there. a package installs on whatever platforms it has an id for (`windows`, `brew` for macos + wsl, or just `macos` / `wsl`). anything from a third-party brew tap gets trusted as it installs, since brew 7 won't touch it otherwise.

- **everywhere:** git, nushell, starship, uv, gh, fnm, fzf, fd, zoxide, ripgrep, etc.
- **unix:** TFormula, tmux, htop, neovim, opencode
- **macos:** aerospace, ghostty, Hex, DropCode
- **windows:** terminal, powertoys, autohotkey
- **personal** (`--personal`): zotero, sioyek, etc., the stuff you wouldn't want on a work laptop

## agent failure log

on unix, `agent-failures summary` shows what's been failing for claude code, codex, opencode and orca workers over the last 7 days (`--days`). claude code records through hooks that the `failure_log` post-install step adds to `~/.claude/settings.json`; the rest is read from their own session files when you run the summary. the log is `~/.local/state/agent-failures/failures.jsonl`. secrets are redacted by pattern, so treat it as private anyway.

## what gets linked

anything under `[files]` in `config.toml` gets symlinked to wherever it belongs on that platform, so editing the live config is editing the repo. if something's already there it gets moved to `~/.dev-backup/<timestamp>/` first, so you won't lose anything.

post-install steps can check whether they're already done (like `gh auth status`), so rerunning the setup won't make you log in again. they can also ask before running, which is how the default shell one works.
