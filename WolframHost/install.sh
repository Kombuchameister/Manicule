#!/bin/zsh
# Sets Manicule's Wolfram host up to start when the app asks for it, instead of running all the time:
# - copies this folder to ~/Library/Application Support/Manicule Wolfram Host, so it doesn't depend on a checkout;
# - a launch agent, com.manicule.wolfram-host, that runs start.sh when kicked and not at login;
# - a launch agent, com.manicule.wolfram-wake, that holds the wake port (the host's port minus one, 8764) on this Mac's
#   Tailscale address and runs wake.sh for each knock. launchd keeps the socket, so nothing runs until the app knocks.
# The host stops itself after 20 minutes without requests. Run again after changing these files or the Tailscale address.
# ./install.sh --remove takes both agents out.
set -euo pipefail
here=${0:A:h}
dest="$HOME/Library/Application Support/Manicule Wolfram Host"
agents=~/Library/LaunchAgents
uid=$(id -u)
for label in com.manicule.wolfram-wake com.manicule.wolfram-host; do
  launchctl bootout gui/$uid/$label 2>/dev/null || true
  rm -f $agents/$label.plist
done
[[ ${1:-} == --remove ]] && { echo "Removed the Wolfram host's launch agents."; exit 0; }

port=${MANICULE_WOLFRAM_PORT:-8765}
ip=$(tailscale ip -4 2>/dev/null | head -1)
[[ -n $ip ]] || { echo "No Tailscale address: is Tailscale running?" >&2; exit 1; }
[[ -s ~/.config/manicule-wolfram/token ]] || { echo "No token yet: run start.sh once, put the token in the app, and stop it." >&2; exit 1; }
mkdir -p $dest $agents
cp "$here/server.py" "$here/worker.wl" "$here/sandbox.sb" "$here/start.sh" "$here/wake.sh" "$dest/"
rm -f "$dest/server.wl"
chmod 755 "$dest/server.py" "$dest/start.sh" "$dest/wake.sh"
agent_path=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin

cat > $agents/com.manicule.wolfram-host.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.manicule.wolfram-host</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>$dest/start.sh</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$agent_path</string>
    <key>MANICULE_WOLFRAM_PORT</key><string>$port</string>
  </dict>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/manicule-wolfram-host.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/manicule-wolfram-host.log</string>
</dict></plist>
PLIST

cat > $agents/com.manicule.wolfram-wake.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.manicule.wolfram-wake</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>$dest/wake.sh</string></array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>$agent_path</string></dict>
  <key>inetdCompatibility</key><dict><key>Wait</key><false/></dict>
  <key>Sockets</key><dict><key>Listener</key><dict>
    <key>SockNodeName</key><string>$ip</string>
    <key>SockServiceName</key><string>$((port - 1))</string>
    <key>SockType</key><string>stream</string>
    <key>SockFamily</key><string>IPv4</string>
  </dict></dict>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/manicule-wolfram-wake.log</string>
</dict></plist>
PLIST

launchctl bootstrap gui/$uid $agents/com.manicule.wolfram-host.plist
launchctl bootstrap gui/$uid $agents/com.manicule.wolfram-wake.plist
echo "Installed. The app wakes the host at http://$ip:$((port - 1))/wake; it answers on port $port and stops after 20 idle minutes."
echo "Log: ~/Library/Logs/manicule-wolfram-host.log"
