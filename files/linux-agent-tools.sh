set -eu

packages=()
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

# Ubuntu 24.04 ships a user namespace exception for Chrome but none for bubblewrap.
if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ] &&
   ! bwrap --ro-bind / / -- true 2>/dev/null && [ ! -e /etc/apparmor.d/bwrap ]; then
    sudo tee /etc/apparmor.d/bwrap >/dev/null <<'PROFILE'
abi <abi/4.0>,
profile bwrap /usr/bin/bwrap flags=(unconfined) {
    userns,
}
PROFILE
    sudo apparmor_parser -r /etc/apparmor.d/bwrap
fi
bwrap --ro-bind / / -- true
