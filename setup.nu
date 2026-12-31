#!/usr/bin/env nu

const REPO = path self .
const CONFIG = path self config.toml
const PAD = 22

# =============================================================================
# Platform detection stuffs
# =============================================================================

def get-platform [] {
    match $nu.os-info.name {
        "windows" => "windows"
        "macos" => "macos"
        "linux" => {
            if ("/proc/version" | path exists) {
                let ver = (open /proc/version | str lowercase)
                if ($ver | str contains "microsoft") { "wsl" } else { "linux" }
            } else { "linux" }
        }
        _ => "unknown"
    }
}

# Config keys that apply here, most general first.
def platform-keys [platform: string] {
    if $platform in ["wsl", "macos", "linux"] { ["all" "unix" $platform] } else { ["all" $platform] }
}

# Values for this platform from a {platform: value} record, or a plain value as-is.
def for-platform [value: any, platform: string] {
    if ($value | describe | str starts-with "record") {
        platform-keys $platform | each {|k| $value | get -o $k }
    } else { [$value] }
}

# =============================================================================
# Packages
# =============================================================================

def get-manager [platform: string] {
    if $platform == "windows" {
        "winget"
    } else if (which brew | is-not-empty) {
        "brew"
    } else if (which apt | is-not-empty) {
        "apt"
    } else {
        null
    }
}

def installed-pkgs [manager: string] {
    match $manager {
        "winget" => (^winget list --disable-interactivity | lines)
        # `brew list` spends ~2s starting up; the Cellar and Caskroom folders hold the same names
        "brew" => {
            let prefix = which brew | get 0.path | path dirname | path dirname
            ["Cellar" "Caskroom"]
            | each {|d| $prefix | path join $d }
            | where { path exists }
            | each {|d| ls -s $d | get name }
            | flatten
        }
        "apt" => (^dpkg-query -W -f '${Package}\n' | lines)
    } | str lowercase
}

def pkg-is-installed [installed: list<string>, manager: string, id: string] {
    let id = $id | str lowercase
    match $manager {
        # winget list is a table, so the id can sit anywhere in a row
        "winget" => ($installed | any {|row| $row | str contains $id })
        # Cellar/Caskroom folders use the bare name, without the tap
        "brew" => (($id | split row "/" | last) in $installed)
        _ => ($id in $installed)
    }
}

def pkg-install [manager: string, id: string, args?: string, --cask] {
    match $manager {
        "winget" => {
            if ($args | is-empty) {
                ^winget install $id --accept-source-agreements --accept-package-agreements --source winget --silent | complete
            } else {
                ^winget install $id --accept-source-agreements --accept-package-agreements --source winget --silent $args | complete
            }
        }
        "brew" => {
            if $cask { ^brew install --cask $id | complete } else { ^brew install $id | complete }
        }
        "apt" => { ^sudo apt install -y $id | complete }
    }
}

# Install several packages in one call so brew can download them in parallel. Output goes
# straight to the terminal; whatever fails is left for the caller to retry one by one.
def pkg-install-batch [manager: string, ids: list<string>, --cask] {
    match $manager {
        "brew" => {
            brew-trust $ids --cask=$cask
            run-dimmed { if $cask { ^brew install --cask ...$ids } else { ^brew install ...$ids } } | ignore
        }
        "apt" => { run-dimmed { ^sudo apt install -y ...$ids } | ignore }
    }
}

# brew 7 won't load anything from a third-party tap until it's trusted
def brew-trust [ids: list<string>, --cask] {
    let tapped = $ids | where {|id| ($id | split row "/" | length) == 3 }
    if ($tapped | is-not-empty) {
        run-dimmed { if $cask { ^brew trust --quiet --cask ...$tapped } else { ^brew trust --quiet --formula ...$tapped } } | ignore
    }
}

# Run a command with its output indented and dimmed under our own lines. Returns whether it
# succeeded. Piped output loses brew's live progress bars but keeps one line per step.
def run-dimmed [cmd: closure] {
    try {
        with-env { HOMEBREW_NO_ENV_HINTS: 1 } {
            do $cmd o+e>| lines | each {|l|
                print $"    (ansi dark_gray)($l | split row "\r" | last | ansi strip)(ansi reset)"
            } | ignore
        }
        true
    } catch { false }
}

# Column width that fits the longest name, and at least PAD.
def name-width [names: list<string>] {
    $names | each { str length } | append ($PAD - 2) | math max | $in + 2
}

# Packages with an id for this platform, as {name, id, args, cask, installed}.
def pkg-entries [cfg: record, platform: string, manager: string, personal: bool] {
    let installed = installed-pkgs $manager
    $cfg.packages
    | transpose group pkgs
    | where {|g| $personal or $g.group != "personal" }
    | each {|g| $g.pkgs | transpose name pkg }
    | flatten
    | each {|e|
        let id = [$manager $platform] | each {|k| $e.pkg | get -o $k } | compact | get -o 0
        if $id != null {
            {
                name: $e.name
                id: $id
                args: ($e.pkg | get -o windows_args)
                cask: ($e.pkg | get -o brew_cask | default false)
                installed: (pkg-is-installed $installed $manager $id)
            }
        }
    }
}

# =============================================================================
# Files
# =============================================================================

# Fill in `{name}` from [paths]. Null when a name has no path on this platform.
def expand-vars [dest: string, paths: record, platform: string] {
    $dest | parse --regex '\{(\w+)\}' | get capture0 | reduce --fold $dest {|name, acc|
        let value = for-platform ($paths | get -o $name) $platform | compact | get -o 0
        if $acc == null or $value == null { null } else { $acc | str replace $"{($name)}" $value }
    }
}

# Every {source, dest} symlink this platform should have.
def file-links [cfg: record, platform: string] {
    let paths = $cfg | get -o paths | default {} | upsert nu $nu.default-config-dir
    $cfg.files | transpose source dests | each {|e|
        let entries = if (($e.dests | describe) =~ '^(list|table)') { $e.dests } else { [$e.dests] }
        $entries
        | each {|d| for-platform $d $platform } | flatten | compact
        | each {|d| expand-vars $d $paths $platform } | compact
        | each {|d| { source: ($REPO | path join $e.source), dest: ($d | path expand --no-symlink) } }
    } | flatten
}

def link-state [source: string, dest: string] {
    if not ($source | path exists) {
        "no source"
    } else if ($dest | path type | is-empty) {
        "missing"
    } else if ($dest | path expand) == ($source | path expand) {
        "linked"
    } else {
        "not linked"
    }
}

def make-link [source: string, dest: string] {
    mkdir ($dest | path dirname)
    if $nu.os-info.name == "windows" {
        let dir_flag = if ($source | path type) == "dir" { ["/D"] } else { [] }
        let result = ^cmd /c mklink ...$dir_flag ($dest | str replace -a "/" "\\") ($source | str replace -a "/" "\\") | complete
        if $result.exit_code != 0 {
            error make { msg: $"($result.stderr | str trim) \(symlinks need Developer Mode: Settings > System > For developers\)" }
        }
    } else {
        ^ln -s $source $dest
    }
}

# Back up dest under ~/.dev-backup/<stamp>/, preserving its path relative to home.
def backup [dest: string, stamp: string, --copy] {
    let rel = try { $dest | path relative-to $nu.home-dir } catch { $dest | path basename }
    let target = $nu.home-dir | path join ".dev-backup" $stamp $rel
    mkdir ($target | path dirname)
    if $copy { cp $dest $target } else { mv $dest $target }
    $target
}

def tilde [p: string] { $p | str replace $nu.home-dir "~" }

# =============================================================================
# Post-install
# =============================================================================

# Hooks and permissions are ordered. Keep existing entries and append missing ones.
def overlay-value [current, desired] {
    let kind = $desired | describe
    if ($kind | str starts-with "record") {
        $desired | transpose key value | reduce --fold ($current | default {}) {|field, result|
            let key = [$field.key] | into cell-path
            $result | upsert $key (overlay-value ($result | get -o $key) $field.value)
        }
    } else if $kind =~ '^(list|table)' {
        $desired | reduce --fold ($current | default []) {|entry, result|
            if $entry in $result { $result } else { $result | append $entry }
        }
    } else {
        $desired
    }
}

def apply-overlays [overlays: record, --check] {
    for file in ($overlays | transpose source dest) {
        let dest = $file.dest | path expand
        let exists = $dest | path exists
        let current = if $exists { open $dest }
        let desired = open ($REPO | path join $file.source)
        let merged = overlay-value $current $desired
        if $exists and $merged == $current { continue }
        if $check { return false }
        if $exists { backup $dest (date now | format date "%Y%m%d-%H%M%S-%f") --copy | ignore }
        mkdir ($dest | path dirname)
        $merged | save -f $dest
    }
    true
}

def post-steps [cfg: record, platform: string] {
    let post = $cfg | get -o post_install | default {}
    platform-keys $platform
    | each {|k| $post | get -o $k | default {} | transpose name step }
    | flatten
    | each {|s|
        if ($s.step | describe | str starts-with "record") {
            {
                name: $s.name,
                overlays: $s.step.overlays?,
                run: ($s.step.run? | default "merge overlays"),
                unless: ($s.step | get -o unless),
                ask: ($s.step | get -o ask),
                interactive: ($s.step | get -o interactive | default false),
            }
        } else {
            { name: $s.name, run: $s.step, unless: null, ask: null, interactive: false }
        }
    }
}

def step-done [step: record] {
    if $step.overlays? != null { return (apply-overlays $step.overlays --check) }
    if $step.unless == null { return false }
    let result = ^nu -c $step.unless | complete
    $result.exit_code == 0 and ($result.stdout | str trim) != "false"
}

# =============================================================================
# Commands
# =============================================================================

# Install packages from config
def "main packages" [
    --dry-run (-n)  # Preview without installing
    --personal (-p)  # Include personal packages
    --config (-c): path = $CONFIG  # Config file path
] {
    let platform = get-platform
    let manager = get-manager $platform
    if ($manager == null) {
        print $"(ansi red)Error:(ansi reset) No package manager found"
        return
    }

    let entries = pkg-entries (open $config) $platform $manager $personal

    let missing = $entries | where not installed
    let pad = name-width $entries.name

    print $"Packages  \((ansi cyan)($platform)(ansi reset) / (ansi cyan)($manager)(ansi reset)\)\n"

    if (not $dry_run and $manager == "brew" and ($missing | is-not-empty)) {
        print $"  (ansi dark_gray)updating brew cache...(ansi reset)" --no-newline
        ^brew update out+err> /dev/null
        print $"(char cr)  (ansi dark_gray)brew cache updated     (ansi reset)"
    }

    # brew and apt take the whole batch at once; anything still missing after that goes
    # through the one-at-a-time path below, which shows its error
    let batch_installed = if (not $dry_run and $manager != "winget" and ($missing | is-not-empty)) {
        for group in ($missing | group-by {|e| $e.cask | into string } | values) {
            pkg-install-batch $manager $group.id --cask=($group.0.cask)
        }
        let now = installed-pkgs $manager
        print ""
        $missing | where {|e| pkg-is-installed $now $manager $e.id } | get name
    } else { [] }

    mut installed_count = 0
    mut skipped_count = 0
    mut failed_count = 0

    for entry in $entries {
        let name_padded = ($entry.name | fill -w $pad -c ' ' -a l)

        if $entry.installed {
            print $"  (ansi dark_gray)✓ ($name_padded) skip(ansi reset)"
            $skipped_count = $skipped_count + 1
            continue
        }

        if $entry.name in $batch_installed {
            print $"  (ansi green)✓ ($name_padded) installed(ansi reset)"
            $installed_count = $installed_count + 1
            continue
        }

        if $dry_run {
            print $"  (ansi cyan)○ ($name_padded) install(ansi reset)"
            $installed_count = $installed_count + 1
            continue
        }

        # Show installing indicator, then overwrite with result
        print $"  (ansi dark_gray)◌ ($name_padded) installing...(ansi reset)" --no-newline
        let result = pkg-install $manager $entry.id $entry.args --cask=$entry.cask

        if $result.exit_code == 0 {
            print $"(char cr)  (ansi green)✓ ($name_padded) installed(ansi reset)     "
            $installed_count = $installed_count + 1
        } else {
            print $"(char cr)  (ansi red)✗ ($name_padded) failed(ansi reset)        "
            $failed_count = $failed_count + 1
            let log = ([($result.stdout | default "") ($result.stderr | default "")] | str join "\n" | str trim)
            $log | lines | each {|l| print $"    (ansi dark_gray)($l | ansi strip)(ansi reset)" } | ignore
        }
    }

    print $"\n  (ansi green)($installed_count) installed(ansi reset) · ($skipped_count) skip · (ansi red)($failed_count) failed(ansi reset)"
}

# Symlink config files into place, moving anything already there to ~/.dev-backup
def "main files" [
    --dry-run (-n)
    --config (-c): path = $CONFIG
] {
    let platform = get-platform
    let stamp = date now | format date "%Y%m%d-%H%M%S"

    print $"Files  \((ansi cyan)($platform)(ansi reset)\)\n"

    for link in (file-links (open $config) $platform) {
        let dest = tilde $link.dest
        let state = link-state $link.source $link.dest
        if $state == "linked" {
            print $"  (ansi dark_gray)✓ ($dest)(ansi reset)"
        } else if $state == "no source" {
            print $"  (ansi red)✗ ($dest)(ansi reset) (ansi dark_gray)($link.source | path relative-to $REPO) not found(ansi reset)"
        } else if $dry_run {
            let note = if $state == "not linked" { "back up + link" } else { "link" }
            print $"  (ansi cyan)○ ($dest)(ansi reset) (ansi dark_gray)($note)(ansi reset)"
        } else {
            try {
                let backed_up = if $state == "not linked" { backup $link.dest $stamp }
                make-link $link.source $link.dest
                let note = if $backed_up == null { "" } else { $" (ansi dark_gray)old copy in (tilde $backed_up)(ansi reset)" }
                print $"  (ansi green)✓ ($dest)(ansi reset)($note)"
            } catch {|e|
                print $"  (ansi red)✗ ($dest)(ansi reset) ($e.msg)"
            }
        }
    }
}

# Build and install the customized DropCode fork on macOS.
def "main drop-code" [
    --dry-run (-n)
] {
    if ((get-platform) != "macos") {
        error make { msg: "DropCode can only be installed on macOS." }
    }

    let repo = ($env.HOME | path join "projects/tools/drop-code")
    let repo_url = "https://github.com/MoRevolution/drop-code.git"
    let branch = "feat/workspace-links-auto-hide"
    let app_dir = ($env.HOME | path join "Applications")
    let app_path = ($app_dir | path join "DropCode.app")

    if $dry_run {
        print $"Would clone/update ($repo_url) at ($repo), build the ($branch) branch, and install to ($app_path)."
        return
    }

    if not ($repo | path exists) {
        ^git clone --branch $branch --single-branch $repo_url $repo
    } else {
        if (^git -C $repo status --porcelain | is-not-empty) {
            error make { msg: $"DropCode has local changes at ($repo); commit or stash them before setup updates it." }
        }
        ^git -C $repo fetch $repo_url $branch
        if (^git -C $repo branch --list $branch | is-empty) {
            ^git -C $repo switch --create $branch FETCH_HEAD
        } else {
            ^git -C $repo switch $branch
            ^git -C $repo merge --ff-only FETCH_HEAD
        }
    }

    ^sh ($repo | path join "scripts/build-app.sh")
    mkdir $app_dir
    ^ditto ($repo | path join ".build/DropCode.app") $app_path
    print $"DropCode installed at ($app_path)"
}

# Generate init files for starship and zoxide
def "main init" [
    --dry-run (-n)
] {
    let nuconfig_dir = $nu.default-config-dir

    mkdir $nuconfig_dir

    # Ensure source targets exist even before the tools are installed.
    for f in ["starship.nu" "zoxide.nu"] {
        let path = $"($nuconfig_dir)/($f)"
        if not ($path | path exists) {
            "" | save --force $path
        }
    }

    if not $dry_run {
        try {
            print "  Generating starship init..."
            ^starship init nu | save --force $"($nuconfig_dir)/starship.nu"
        } catch { print "  (starship not found yet)" }

        try {
            print "  Generating zoxide init..."
            ^zoxide init nushell | save --force $"($nuconfig_dir)/zoxide.nu"
        } catch { print "  (zoxide not found yet)" }
    }
}

# Run post-install steps, skipping ones whose `unless` check passes
def "main post-install" [
    --dry-run (-n)
    --config (-c): path = $CONFIG
] {
    let steps = post-steps (open $config) (get-platform)
    if ($steps | is-empty) {
        print "No post-install steps for this platform."
        return
    }

    cd $REPO
    for step in $steps {
        let name_padded = ($step.name | fill -w $PAD -c ' ' -a l)
        if (step-done $step) {
            print $"  (ansi dark_gray)✓ ($name_padded) done(ansi reset)"
        } else if $dry_run {
            print $"  (ansi cyan)○ ($name_padded)(ansi reset) (ansi dark_gray)($step.run)(ansi reset)"
        } else if $step.ask != null and (try { input $"  ? ($name_padded) ($step.ask) [y/N] " } catch { "" } | str trim | str lowercase) != "y" {
            # Replace the question line, as the running line below does
            print $"(ansi -e '1A')(char cr)(ansi erase_line)  (ansi dark_gray)○ ($name_padded) skipped(ansi reset)"
        } else {
            if $step.ask != null { print -n $"(ansi -e '1A')(char cr)(ansi erase_line)" }
            print $"  ◌ ($name_padded) running..."
            let ok = if $step.overlays? != null {
                apply-overlays $step.overlays
            } else if $step.interactive {
                try { nu -c $step.run; true } catch { false }
            } else {
                run-dimmed { ^nu -c $step.run }
            }
            if $ok {
                print $"  (ansi green)✓ ($name_padded) ok(ansi reset)"
            } else {
                print $"  (ansi red)✗ ($name_padded) failed(ansi reset)"
            }
        }
    }
}

# Pull this repo, install and link anything new, then upgrade every package
def "main update" [
    --dry-run (-n)
    --personal (-p)  # Include personal packages
    --config (-c): path = $CONFIG
    --no-pull  # Skip git pull
] {
    if not $no_pull and not $dry_run {
        print "── Pull ──"
        let before = ^git -C $REPO rev-parse HEAD | str trim
        try { ^git -C $REPO pull --ff-only } catch {
            print $"(ansi yellow)pull failed, carrying on with the local copy(ansi reset)"
        }
        # nu parsed this file before the pull, so rerun it if the pull changed it
        if (^git -C $REPO diff --quiet $before HEAD -- setup.nu | complete).exit_code != 0 {
            nu ($REPO | path join setup.nu) update --no-pull --personal=$personal --config $config
            return
        }
        print ""
    }

    print "── Packages ──"
    main packages --dry-run=$dry_run --personal=$personal --config $config

    print "\n── Files ──"
    main files --dry-run=$dry_run --config $config

    print "\n── Upgrade ──"
    let platform = get-platform
    let manager = get-manager $platform
    if $manager == "brew" and not $dry_run {
        let entries = pkg-entries (open $config) $platform $manager $personal
        brew-trust ($entries | where not cask | get id)
        brew-trust ($entries | where cask | get id) --cask
    }
    let ok = match [$manager $dry_run] {
        ["brew" true] => (run-dimmed { ^brew outdated })
        ["brew" false] => (run-dimmed { ^brew upgrade })
        ["winget" true] => (run-dimmed { ^winget upgrade })
        ["winget" false] => (run-dimmed { ^winget upgrade --all --accept-source-agreements --accept-package-agreements --silent })
        ["apt" true] => (run-dimmed { ^sudo apt update; ^apt list --upgradable })
        ["apt" false] => (run-dimmed { ^sudo apt update; ^sudo apt upgrade -y })
        _ => false
    }
    if $dry_run {
        print $"\n  (ansi cyan)○ the packages above would be upgraded(ansi reset)"
    } else if $ok {
        print $"\n  (ansi green)✓ everything upgraded(ansi reset)"
    } else {
        print $"\n  (ansi red)✗ some upgrades failed, see above(ansi reset)"
    }
}

# Show what's installed, linked, and done
def "main status" [
    --personal (-p)  # Include personal packages
    --config (-c): path = $CONFIG
] {
    let platform = get-platform
    let manager = get-manager $platform
    let cfg = open $config

    print $"Status  \((ansi cyan)($platform)(ansi reset) / (ansi cyan)($manager)(ansi reset)\)"

    print "\n── Packages ──"
    if $manager != null {
        let entries = pkg-entries $cfg $platform $manager $personal
        let pad = name-width $entries.name
        for entry in $entries {
            let name_padded = ($entry.name | fill -w $pad -c ' ' -a l)
            if $entry.installed {
                print $"  (ansi green)✓(ansi reset) ($name_padded) (ansi dark_gray)installed(ansi reset)"
            } else {
                print $"  (ansi red)✗(ansi reset) ($name_padded) (ansi dark_gray)missing(ansi reset)"
            }
        }
        print $"\n  ($entries | where installed | length)/($entries | length) installed"
    }

    print "\n── Files ──"
    for link in (file-links $cfg $platform) {
        let state = link-state $link.source $link.dest
        let mark = if $state == "linked" { $"(ansi green)✓" } else { $"(ansi red)✗" }
        print $"  ($mark)(ansi reset) (tilde $link.dest) (ansi dark_gray)($state)(ansi reset)"
    }

    print "\n── Post-install ──"
    # checks like `gh auth status` take most of a second, so run them side by side
    let steps = post-steps $cfg $platform | par-each --keep-order {|s| $s | insert done (step-done $s) }
    for step in $steps {
        let name_padded = ($step.name | fill -w $PAD -c ' ' -a l)
        if $step.unless == null and $step.overlays? == null {
            print $"  (ansi dark_gray)· ($name_padded) no check(ansi reset)"
        } else if $step.done {
            print $"  (ansi green)✓(ansi reset) ($name_padded) (ansi dark_gray)done(ansi reset)"
        } else {
            print $"  (ansi red)✗(ansi reset) ($name_padded) (ansi dark_gray)pending(ansi reset)"
        }
    }
}

# Run full setup (packages + files + init + post-install)
def "main all" [
    --dry-run (-n)  # Preview without making changes
    --personal (-p)  # Include personal packages
    --config (-c): path = $CONFIG  # Config file path
] {
    print $"(ansi blue_bold)Dev Environment Setup(ansi reset)\n"

    if $dry_run { print $"(ansi yellow)DRY RUN MODE(ansi reset)\n" }

    print "── Packages ──"
    main packages --dry-run=$dry_run --personal=$personal --config $config

    print "\n── Files ──"
    main files --dry-run=$dry_run --config $config

    print "\n── Init ──"
    main init --dry-run=$dry_run

    print "\n── Post-install ──"
    main post-install --dry-run=$dry_run --config $config

    print $"\n(ansi green_bold)Done!(ansi reset)"
}

# Run full setup (same as `all`)
def main [
    --dry-run (-n)  # Preview without making changes
    --personal (-p)  # Include personal packages
    --config (-c): path = $CONFIG  # Config file path
] {
    main all --dry-run=$dry_run --personal=$personal --config $config
}
