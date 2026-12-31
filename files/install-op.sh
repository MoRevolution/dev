#!/bin/bash
set -euo pipefail

arch=$(dpkg --print-architecture)
keyring=/usr/share/keyrings/1password-archive-keyring.gpg
signer=AC2D62742012EA22
curl -fsSL https://downloads.1password.com/linux/keys/1password.asc |
    sudo gpg --batch --yes --dearmor -o "$keyring"
echo "deb [arch=$arch signed-by=$keyring] https://downloads.1password.com/linux/debian/$arch stable main" |
    sudo tee /etc/apt/sources.list.d/1password.list >/dev/null

sudo install -D -m 644 "$keyring" "/usr/share/debsig/keyrings/$signer/debsig.gpg"
sudo mkdir -p "/etc/debsig/policies/$signer"
curl -fsSL https://downloads.1password.com/linux/debian/debsig/1password.pol |
    sudo tee "/etc/debsig/policies/$signer/1password.pol" >/dev/null
sudo apt-get update
sudo apt-get install 1password-cli
