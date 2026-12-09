#!/bin/zsh
# Run by launchd for each connection to the wake port (install.sh sets it up), with the connection as stdin and stdout.
# `POST /wake` with the host's token starts the host job if it isn't running; launchd holds the port, so nothing of this
# runs while no one knocks.
set -u
token=$(<~/.config/manicule-wolfram/token)
reply() { printf 'HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' "$1" ${#2} "$2"; }
IFS= read -r -t 5 request || exit 0
auth=""
while IFS= read -r -t 5 line; do
  line=${line%$'\r'}
  [[ -z $line ]] && break
  [[ ${line:l} == authorization:* ]] && auth=${${line#*:}## }
done
[[ $auth == "Bearer $token" ]] || { reply "401 Unauthorized" '{"ok":false,"error":"Wrong or missing token."}'; exit 0; }
[[ $request == "POST /wake "* ]] || { reply "404 Not Found" '{"ok":false,"error":"Use POST /wake."}'; exit 0; }
launchctl kickstart gui/$(id -u)/com.manicule.wolfram-host >/dev/null 2>&1
reply "202 Accepted" '{"ok":true}'
