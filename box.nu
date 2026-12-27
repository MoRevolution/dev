# `dev box` and `dev worker-access`. setup.nu sources this file, so its helpers work here.

const ORCA_PORT = 6768
const BOX_FILES = path self files/box
const AGENT_INSTALLERS = {
    claude: "https://claude.ai/install.sh"
    codex: "https://chatgpt.com/codex/install.sh"
    devin: "https://cli.devin.ai/install.sh"
}

const SHELL_FILES = [("~/.bashrc" | path expand) ("~/.profile" | path expand)]
const SHELL_PATH_LINES = [
    'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"'
    'export PATH="$HOME/.local/bin:$PATH"'
]

def has [command: string] { which $command | is-not-empty }

# Piping to `ignore` would hide the exit code.
def --wrapped succeeds [...command] { (run-external ...$command | complete).exit_code == 0 }

# A check fails when it errors or returns false.
def passes [check: closure] {
    try { (do $check e> /dev/null) != false } catch { false }
}

def add-line [file: path, line: string] {
    if not ($file | path exists) or $line not-in (open --raw $file | lines) {
        $"($line)\n" | save --append $file
    }
}

def install-orca [] {
    let arch = if $nu.os-info.arch == "aarch64" { "arm64" } else { "x64" }
    let release = "https://github.com/stablyai/orca/releases/latest/download"
    let archive = $"orca-server-linux-($arch).tar.gz"
    cd (mktemp --directory)
    ^curl -fsSLO $"($release)/($archive)" -O $"($release)/orca-server-sha256sums.txt"
    ^sha256sum --check --ignore-missing --status orca-server-sha256sums.txt
    ^sudo mkdir -p /opt/orca-server
    ^sudo tar -xzf $archive -C /opt/orca-server --strip-components=1
    ^sudo ln -sf /opt/orca-server/bin/orca-ide /usr/local/bin/orca-ide
    rm $archive
}

# ~/.gitconfig links into this repo, so machine-specific settings go in git's other global file.
def configure-git [] {
    let key = "~/.ssh/git_signing" | path expand
    let config = "~/.config/git/config" | path expand
    mkdir ($key | path dirname) ($config | path dirname)
    if not ($key | path exists) { ^ssh-keygen -q -t ed25519 -N "" -C $"(sys host | get hostname) signing" -f $key }
    ^git config --file $config gpg.format ssh
    ^git config --file $config user.signingkey $"($key).pub"
    ^git config --file $config commit.gpgsign true
    # Set here so `gh auth login` doesn't write its own copy into the linked ~/.gitconfig.
    ^git config --file $config credential.https://github.com.helper '!gh auth git-credential'
}

def install-worker [] {
    let units = "~/.config/systemd/user" | path expand
    mkdir $units ~/.local/bin ~/.local/state/worker
    touch ~/.local/state/worker/last-used
    ^ln -sf ($BOX_FILES | path join worker.nu) ("~/.local/bin/worker" | path expand)
    cp ...(glob $"($BOX_FILES)/worker-idle.*") $units
    ^systemctl --user daemon-reload
    ^systemctl --user enable -q --now worker-idle.timer
}

# In order: the firewall has to be up before the Orca service opens its port.
def box-steps [box: record]: nothing -> list<record<name: string, done: closure, run: closure>> {
    let agents = $box.agents
    let mcp_adds = $agents | each {|agent|
        $box.mcp | transpose name command | each {|server| { agent: $agent, name: $server.name, command: $server.command } }
    } | flatten
    [
        {
            name: "system packages"
            done: { let have = installed-pkgs apt; [build-essential nftables rsync] | all { $in in $have } }
            run: { ^sudo apt-get update -qq; ^sudo apt-get install -y -qq build-essential nftables rsync }
        }
        {
            name: "4 GB swap"
            done: { ^swapon --show | is-not-empty }
            run: {
                ^sudo fallocate -l 4G /swapfile
                ^sudo chmod 600 /swapfile
                ^sudo mkswap /swapfile
                ^sudo swapon /swapfile
                "/swapfile none swap sw 0 0\n" | ^sudo tee -a /etc/fstab
            }
        }
        {
            name: "shell PATH"
            done: { $SHELL_FILES | all {|f| let have = open --raw $f | lines; $SHELL_PATH_LINES | all { $in in $have } } }
            run: { for file in $SHELL_FILES { for line in $SHELL_PATH_LINES { add-line $file $line } } }
        }
        {
            name: "agents"
            done: { $agents | all { has $in } }
            run: {
                for agent in ($agents | where not (has $it)) {
                    # Devin's installer fails if you skip its login, so the check above decides.
                    try { ^curl -fsSL ($AGENT_INSTALLERS | get $agent) | ^bash }
                }
            }
        }
        {
            name: "node"
            done: { has npm }
            run: { ^brew install node }
        }
        {
            name: "playwright"
            done: { (has playwright-mcp) and (glob ~/.cache/ms-playwright/chromium-* | is-not-empty) }
            run: {
                ^npm install -g --no-fund --no-audit @playwright/mcp@0.0.88
                ^npx --yes --prefix $"(^npm root -g | str trim)/@playwright/mcp" playwright install --with-deps chromium
            }
        }
        {
            name: "agent mcp servers"
            done: { $mcp_adds | all {|add| succeeds $add.agent mcp get $add.name } }
            run: {
                for add in ($mcp_adds | where {|add| not (succeeds $add.agent mcp get $add.name) }) {
                    let scope = if $add.agent == "codex" { [] } else { [--scope user] }
                    ^$add.agent mcp add ...$scope $add.name -- ...$add.command
                }
            }
        }
        {
            name: "signed commits"
            done: { (^git config commit.gpgsign | str trim) == "true" }
            run: { configure-git }
        }
        {
            name: "orca"
            done: { has orca-ide }
            run: { install-orca }
        }
        {
            name: "tailscale"
            done: { has tailscale }
            run: { ^curl -fsSL https://tailscale.com/install.sh | ^sh }
        }
        {
            name: "tailscale sign-in"
            done: { ^tailscale ip -4 | is-not-empty }
            run: { ^sudo tailscale up }
        }
        {
            name: "orca firewall"
            done: { ^sudo nft list table inet orca | str contains $"dport ($ORCA_PORT) drop" }
            run: {
                ^sudo cp ($BOX_FILES | path join orca-firewall.nft) /etc/
                ^sudo cp ($BOX_FILES | path join orca-firewall.service) /etc/systemd/system/
                ^sudo systemctl daemon-reload
                ^sudo systemctl enable -q --now orca-firewall
            }
        }
        {
            name: "orca service"
            done: { succeeds systemctl --user is-active orca-serve }
            run: {
                ^sudo loginctl enable-linger $env.USER
                let address = ^tailscale ip -4 | lines | first
                # Its output can include a pairing link.
                ^orca-ide serve service install --port $ORCA_PORT --refuse-public --pairing-address $address | ignore
                ^orca-ide skills install --skill orca-cli --skill orchestration
            }
        }
    ]
}

def worker-step [] {
    {
        name: "sleeping worker"
        done: { succeeds systemctl --user is-active worker-idle.timer }
        run: { install-worker }
    }
}

def box-sign-ins [box: record]: nothing -> list<record<name: string, done: closure, fix: string>> {
    let agents = $box.agents | each {|agent|
        {
            name: $"($agent) in orca"
            done: { ^orca-ide account list --json | from json | get result | get $agent | $in.activeAccountId != null }
            fix: $"orca-ide account add --agent ($agent)"
        }
    }
    [
        {
            name: "git identity"
            done: { ^git config user.email | is-not-empty }
            fix: "git config --global user.name <name>, then the same for user.email"
        }
        { name: "github", done: { succeeds gh auth status }, fix: "gh auth login" }
        {
            name: "orca"
            done: { ^orca-ide auth status --json | from json | $in.result.state == "signed-in" }
            fix: "orca-ide auth login"
        }
        ...$agents
    ]
}

# Set up an Ubuntu server as an always-on Orca box, along with everything in the config
def "main box" [
    --dry-run (-n)  # Show what's done and what's missing
    --worker  # Also install `worker`, for a second VM that sleeps when idle
    --config (-c): path = $CONFIG  # Your own config skips these dotfiles
] {
    if (get-platform) != "linux" { error make { msg: "`dev box` runs on the server, not here." } }
    $env.PATH = $env.PATH | prepend [("~/.local/bin" | path expand) /home/linuxbrew/.linuxbrew/bin] | uniq

    let box = open $config | get box

    if not $dry_run {
        main packages --config $config
        main files --config $config
        if $config == $CONFIG { main init }
    }

    print "\n── Box ──"
    for step in (box-steps $box | append (if $worker { [(worker-step)] } else { [] })) {
        let name = $step.name | fill -w $PAD
        if (passes $step.done) {
            print $"  (ansi dark_gray)✓ ($name) done(ansi reset)"
        } else if $dry_run {
            print $"  (ansi cyan)○ ($name) missing(ansi reset)"
        } else {
            print $"  ◌ ($name) running..."
            let problem = try { do $step.run; "" } catch {|e| $e.msg }
            if not (passes $step.done) {
                print $"  (ansi red)✗ ($name) ($problem)(ansi reset)\n\nFix that, then run this again."
                exit 1
            }
            print $"  (ansi green)✓ ($name) ok(ansi reset)"
        }
    }

    print "\n── Post-install ──"
    main post-install --dry-run=$dry_run --config $config

    print "\n── Sign-ins ──"
    for account in (box-sign-ins $box) {
        let name = $account.name | fill -w $PAD
        if (passes $account.done) {
            print $"  (ansi dark_gray)✓ ($name) done(ansi reset)"
        } else {
            print $"  (ansi red)✗ ($name)(ansi reset) ($account.fix)"
        }
    }
}

# Let an exe.dev box wake, pause and SSH into its worker VM. Run on your laptop, again every 30 days
def "main worker-access" [
    box: string  # exe.dev name of the always-on VM
    worker: string  # exe.dev name of the VM that sleeps
] {
    try { ^ssh exe.dev tag $worker orca-worker }

    # The key goes straight from one exe.dev command to the other, so it never shows or reaches the box.
    let known = (^ssh exe.dev integrations show worker-power | complete).exit_code == 0
    let target = if $known {
        [edit worker-power --bearer=-]
    } else {
        [add http-proxy --name=worker-power --target=https://exe.dev --bearer=- $"--attach=vm:($box)"]
    }
    let label = $"orca-worker-power-(date now | format date '%Y%m%d')"
    ^ssh exe.dev ssh-key generate-api-key $"--label=($label)" --tag=orca-worker --cmds=ls,pause,resume --exp=30d --json
    | from json | get token | ^ssh exe.dev integrations ...$target

    let host = $"($box).exe.xyz"
    if (^ssh $host "test -f ~/.ssh/orca_worker" | complete).exit_code != 0 {
        ^ssh $host 'ssh-keygen -q -t ed25519 -N "" -C orca-worker-ssh -f ~/.ssh/orca_worker && cat ~/.ssh/orca_worker.pub'
        | ^ssh exe.dev ssh-key add $"--vm=($worker)"
    }
}
