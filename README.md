# dev

i've had to set up 9 laptops/vms over the past 3 years (4 in the past 5 months as of april 2026, don't ask why), and i'm tired. this is my attempt to semi-automate that and make myself less irritable.

> **note:** i haven't tested this as much on wsl or other linux flavors so feel free to open an issue or a PR

to get started...

## get nushell first

**windows:** `winget install Nushell.Nushell`, and turn on Developer Mode (Settings > System > For developers) so the setup can make symlinks

**macos / wsl:** install [homebrew](https://brew.sh), then `brew install nushell`

## run the setup script

```nushell
nu setup.nu                      # run everything
nu setup.nu packages             # install tools
nu setup.nu init                 # generate starship/zoxide init files
nu setup.nu files                # symlink configs into place
nu setup.nu post-install         # gh auth, fnm lts, default shell, wallpaper
nu setup.nu status               # see what's installed, linked, and done
nu setup.nu update               # git pull, add anything new, upgrade everything
```

add `--dry-run` to preview without doing anything.

## what gets installed

everything lives in `config.toml` — edit it to swap in your own. mine are pretty basic right now and i'll probably keep adding to it. a package installs on whichever platforms it has an id for (`windows`, `brew` for macos + wsl, or just `macos` / `wsl`), and packages from third-party brew taps get trusted one by one as they install, since brew 7 won't touch them otherwise.

- **everywhere** — git, nushell, starship, uv, gh, fnm, fzf, fd, zoxide, ripgrep, etc.
- **unix** — TFormula, tmux, htop, neovim
- **macos** — aerospace, ghostty, Hex, DropCode
- **windows** — terminal, powertoys, autohotkey
- **personal** (add `--personal` flag) — zotero, sioyek, etc., the stuff you wouldn't want on a work laptop

## what gets linked

anything in the `[files]` section of `config.toml` gets symlinked to the right place per platform, so editing the live config edits the repo too. if something's already sitting at a destination it gets moved to `~/.dev-backup/<timestamp>/` first, nothing gets overwritten.

post-install steps can have an `unless` check (like `gh auth status`), so rerunning setup doesn't ask you to log in again.

## after setup

restart your terminal. post-install makes nushell your default shell on unix; on windows, set it in windows terminal settings.

from then on `dev` runs `setup.nu` from any directory (`dev status`, `dev update`, `dev all` for everything). plain `dev` shows the help.
