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

## an always-on box for agents

[orca](https://orca.dev) runs claude, codex and devin on a server, so they keep going when the laptop's closed and you can talk to them from your phone or slack. any ubuntu server works (i use an [exe.dev](https://exe.dev) vm). on a fresh one:

```sh
sudo apt-get install -y build-essential curl git
NONINTERACTIVE=1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)" && brew install nushell
git clone https://github.com/MoRevolution/dev ~/projects/dev && cd ~/projects/dev
nu setup.nu box
```

run it yourself rather than through an agent, since it prints sign-in links. it stops at the first thing that fails, and rerunning picks up from there. at the end it lists the sign-ins that are left, and `dev box --dry-run` shows all of that without changing anything. orca's port only opens to your tailscale network.

then run `orca-ide pair --address (tailscale ip -4)` on the box (bash wants a `$` before the bracket) and paste the link into orca on your laptop, under Settings > Remote Orca Servers. the link gives full control of the box, so treat it like a password.

**just want the box?** `dev box` also links my dotfiles, including my git name. to skip all of that, write your own toml with the same sections as `config.toml` (`[box]`, `[packages]` and `[files]`, which can be empty) and run `nu setup.nu box --config ~/path/to/yours.toml`.

**heavy jobs:** `dev box --worker` adds a `worker` command that runs things on a second, bigger exe.dev vm and lets it sleep after 30 idle minutes. run `dev worker-access <box> <worker>` on your laptop first so the box is allowed to wake it. that lasts 30 days, then you run it again.

## what gets installed

everything lives in `config.toml`, so swap in your own stuff there. anything that can't be public goes in a second config, with its files next to it: `dev all --config ~/path/to/config.toml`. a package installs on whatever platforms it has an id for (`windows`, `brew` for macos + wsl, or just `macos` / `wsl`). anything from a third-party brew tap gets trusted as it installs, since brew 7 won't touch it otherwise.

- **everywhere:** git, nushell, starship, uv, gh, fnm, fzf, fd, zoxide, ripgrep, etc.
- **unix:** TFormula, tmux, htop, neovim, opencode
- **macos:** aerospace, ghostty, Hex, DropCode
- **windows:** terminal, powertoys, autohotkey
- **personal** (`--personal`): zotero, sioyek, etc., the stuff you wouldn't want on a work laptop

## what gets linked

anything under `[files]` in `config.toml` gets symlinked to wherever it belongs on that platform, so editing the live config is editing the repo. if something's already there it gets moved to `~/.dev-backup/<timestamp>/` first, so you won't lose anything.

post-install steps can check whether they're already done (like `gh auth status`), so rerunning the setup won't make you log in again. they can also ask before running, which is how the default shell one works.
