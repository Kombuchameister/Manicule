# Wolfram host

Lets Manicule's assistant run Wolfram Language on the Wolfram Engine on this Mac, from the iPad over Tailscale.

    ./start.sh

It prints the address to put in the app, by the Mac's Tailscale name (iOS allows plain HTTP to `*.ts.net`
names but not to a bare `100.x` address) (Settings › Assistant › Wolfram), and keeps the token the app needs in
`~/.config/manicule-wolfram/token` (made on first start; paste it into the app once).

- `POST /run` with `{"code": "..."}` and `Authorization: Bearer <token>` runs the code on its own, in a fresh context,
  for at most 30 seconds and 2 GB, and answers `{"ok": true, "tex", "text", "messages", "seconds"}` or
  `{"ok": false, "error", "messages"}`. `GET /health` says whether it is up.
- It listens only on this Mac's Tailscale address, and answers only with the token.
- The kernel runs in a macOS sandbox (`sandbox.sb`): no outgoing network, no writes outside `~/Library` (Wolfram's
  licence needs it), and no reads of keys, mail, messages, documents or this repository. Functions that reach files,
  processes or the network are refused before the code runs, as a second fence.
- Results that are pictures are refused for now: formulas and values only.

The free Wolfram Engine licence allows only a couple of kernels at once. A test run that is killed can leave its kernel
running and hold a slot ("not activated" errors): `pgrep -fl WolframKernel` shows them.
