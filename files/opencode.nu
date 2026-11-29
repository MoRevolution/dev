# opencode.nu — opencode helpers for nushell
# Loaded via config.nu: source ($nu.default-config-dir | path join "opencode.nu")
# Web UI:  opencode-web start [--open] | open | stop | restart | status | log
# TUI:     plain opencode; `ocm` in config.nu runs it through tformula for LaTeX
# Requires: opencode v2 (brew: anomalyco/tap/opencode-v2); tformula is optional

def _opencode-service-url [] {
    let out = (^opencode service start | str trim)
    if ($out | is-empty) {
        error make { msg: "opencode service did not report a URL" }
    }
    $out
}

def _opencode-open-url [url: string] {
    if $nu.os-info.name == "macos" {
        ^open $url
    } else if $nu.os-info.name == "windows" {
        ^cmd.exe /c start "" $url | ignore
    } else if not (which wslview | is-empty) {
        ^wslview $url
    } else {
        ^explorer.exe $url | ignore
    }
}

# Start the background service (idempotent) and print its URL.
export def "opencode-web start" [
    --open (-o)   # open the web UI in a browser
] {
    if $open {
        opencode-web open
    } else {
        print $"opencode web: (_opencode-service-url)"
    }
}

# Print (and open) a fresh one-time login link for the web UI.
# Links expire after 5 minutes, so `opencode-web open` makes a new one each time.
export def "opencode-web open" [
    --print (-p)   # print the link without opening a browser
] {
    let url = (_opencode-service-url)
    let links = (
        ^opencode pair --url $url
        | lines
        | where {|line| $line =~ '^\s*https?://' }
    )
    if ($links | is-empty) {
        error make { msg: "could not get a pair link from opencode" }
    }
    let link = ($links | first | str trim)
    print $"opencode web: ($url)"
    print $"login link: ($link) - one use, expires in 5 minutes"
    if not $print { _opencode-open-url $link }
}

export def "opencode-web stop" [] {
    ^opencode service stop
}

export def "opencode-web restart" [] {
    ^opencode service restart
}

export def "opencode-web status" [] {
    let out = (^opencode service status | str trim)
    if $out == "stopped" {
        print "opencode web: stopped"
    } else {
        print $"opencode web: running at ($out)"
    }
}

# The service shares opencode's main log; it has no separate log file.
export def "opencode-web log" [
    --follow (-f)                 # tail -f
    --lines (-n): int = 50
] {
    let log = ($env.HOME | path join ".local/share/opencode/log/opencode.log")
    if not ($log | path exists) {
        print $"log not found: ($log)"
        return
    }
    if $follow {
        ^tail -f $log
    } else {
        ^tail -n $lines $log
    }
}

# The common case: make sure the service is up and get a browser tab.
export alias ocw = opencode-web start --open
export alias ocws = opencode-web start
export alias ocwo = opencode-web open
export alias ocwk = opencode-web stop
export alias ocwr = opencode-web restart
export alias ocwst = opencode-web status

