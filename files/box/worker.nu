#!/usr/bin/env nu

const SELF = path self
const STATE = "~/.local/state/worker" | path expand
const IDLE_AFTER = 30min

# exe.dev adds the key on its side. It only reaches VMs tagged `orca-worker`.
def exe [command: string] {
    http post --content-type text/plain --raw https://worker-power.int.exe.xyz/exec $command
}

def worker-vm []: nothing -> record<vm_name: string, status: string> {
    exe ls | from json | get vms | select vm_name status | first
}

def last-used [] { $STATE | path join last-used }

def sh-quote []: string -> string { $"'($in | str replace --all "'" "'\\''")'" }

# Runs heavy commands on a second VM that sleeps when nobody needs it
def main [] { ^nu $SELF --help }

# Show the worker's name and whether it's running
def "main status" [] { worker-vm }

# Wake the worker without running anything
def "main wake" [] {
    touch (last-used)
    let vm = worker-vm
    if $vm.status != "running" { exe $"resume ($vm.vm_name)" | ignore }
}

# Pause the worker now
def "main pause" [] { exe $"pause ((worker-vm).vm_name)" | ignore }

# Copy this git checkout to the worker and run a command there.
#
# Gitignored and .env files aren't copied, and nothing is copied back.
# For pipes or &&, use: worker run bash -c '...'
def --wrapped "main run" [...command] {
    let command = $command | each { into string } # or nu expands a quoted '*.py' here
    try { ^flock --shared ($STATE | path join lock) nu $SELF run-locked ...$command }
    exit $env.LAST_EXIT_CODE
}

# What `run` does once it holds the lock
def --wrapped "main run-locked" [...command] {
    main wake
    let host = $"((worker-vm).vm_name).exe.xyz"
    let ssh = [-i ("~/.ssh/orca_worker" | path expand) -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15]
    let root = ^git rev-parse --show-toplevel | str trim
    let dest = $"work/($root | path relative-to $nu.home-dir | str replace --all '/' '.')"
    let folder = $dest | path join (^git rev-parse --show-prefix | str trim) | sh-quote

    ^ssh ...$ssh $host $"mkdir -p ($dest | sh-quote)"
    (^rsync -a --delete --exclude=.git --exclude=.env --exclude=.env.* "--filter=:- .gitignore"
        -e $"ssh ($ssh | str join ' ')" $"($root)/" $"($host):($dest)/")
    try { ^ssh ...$ssh $host $"cd ($folder) && ($command | each { into string | sh-quote } | str join ' ')" }
    let exit_code = $env.LAST_EXIT_CODE
    touch (last-used)
    exit $exit_code
}

# Pause unless something ran recently (the timer calls this)
def "main pause-if-idle" [] {
    let idle = (date now) - (ls (last-used) | get 0.modified)
    if $idle > $IDLE_AFTER and (worker-vm).status == "running" { main pause }
}
