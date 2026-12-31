set -eu

packages=()
for package in "$@"; do
    if ! dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -qx installed; then
        packages+=("$package")
    fi
done
if ! command -v bwrap >/dev/null; then
    packages+=(bubblewrap)
fi
if ! command -v google-chrome >/dev/null && [ "$(dpkg --print-architecture)" = amd64 ]; then
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/chrome.deb"; rmdir "$tmp"' EXIT
    curl -fsSL https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o "$tmp/chrome.deb"
    packages+=("$tmp/chrome.deb")
fi
if (( ${#packages[@]} )); then
    sudo env NEEDRESTART_MODE=l apt-get install -y --no-install-recommends "${packages[@]}"
fi

if [ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
    sudo tee /etc/sysctl.d/90-dev-agents.conf >/dev/null <<'SYSCTL'
kernel.apparmor_restrict_unprivileged_userns = 0
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
SYSCTL
    sudo sysctl -p /etc/sysctl.d/90-dev-agents.conf
fi
bwrap --ro-bind / / -- true
