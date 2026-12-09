#!/bin/zsh
# Starts Manicule's Wolfram host on this Mac's Tailscale address, port 8765 unless MANICULE_WOLFRAM_PORT says otherwise.
# The token the app needs is in ~/.config/manicule-wolfram/token; it is made the first time.
set -euo pipefail
here=${0:A:h}
port=${MANICULE_WOLFRAM_PORT:-8765}
ip=$(tailscale ip -4 2>/dev/null | head -1)
[[ -n $ip ]] || { echo "No Tailscale address: is Tailscale running?" >&2; exit 1; }
tokenfile=~/.config/manicule-wolfram/token
if [[ ! -s $tokenfile ]]; then
  mkdir -p ${tokenfile:h} && chmod 700 ${tokenfile:h}
  (umask 077; openssl rand -hex 24 > $tokenfile)
  echo "Made a new token in $tokenfile"
fi
export MANICULE_WOLFRAM_TOKEN=$(<$tokenfile)
export MANICULE_WOLFRAM_ADDRESS="$ip:$port"
# The app reaches it by its Tailscale name: iOS allows plain HTTP to *.ts.net names (Tailscale encrypts the traffic),
# not to the bare 100.x address.
name=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)
echo "Address for the app: http://${name:-$ip}:$port"
exec sandbox-exec -f $here/sandbox.sb -D HOME=$HOME -D HOST=$here wolframscript -file $here/server.wl
