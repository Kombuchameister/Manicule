# Wolfram host

Lets Manicule's assistant run Wolfram Language on the Wolfram Engine on this Mac, from the iPad over Tailscale.

    ./start.sh        # once, to make the token and print the address; paste both into the app, then stop it
    ./install.sh      # from then on the host starts when the app asks and stops after 20 idle minutes

`install.sh` copies this folder to `~/Library/Application Support/Manicule Wolfram Host` and adds two launch agents:
`com.manicule.wolfram-host`, which runs `start.sh` only when kicked, and `com.manicule.wolfram-wake`, which holds the port
below the host's (8764) on the Tailscale address. launchd keeps that socket itself, so nothing runs while idle; a
`POST /wake` with the token runs `wake.sh`, which kicks the host. The app knocks when Wolfram is turned on in the
assistant's bar, when a run finds the host stopped, and when code is handed to the assistant. Idle, the running kernel
held about 160 MB and woke ~75 times a second for its listening loop, so it stops when unused. `./install.sh --remove`
takes the agents out; logs are in `~/Library/Logs/manicule-wolfram-*.log`.

It prints the address to put in the app, by the Mac's Tailscale name (iOS allows plain HTTP to `*.ts.net`
names but not to a bare `100.x` address) (Settings › Assistant › Wolfram), and keeps the token the app needs in
`~/.config/manicule-wolfram/token` (made on first start; paste it into the app once).

- `POST /run` with `{"code": "..."}` and `Authorization: Bearer <token>` spawns a fresh, sandboxed Wolfram worker in a per-request context (`worker.wl` supervised by `server.py`), runs the code for at most 30 seconds and 2 GB, and answers `{"ok": true, "tex", "text", "messages", "seconds"}` or `{"ok": false, "error", "messages"}`. `GET /health` says whether the host is up.
- The supervisor listens only on this Mac's Tailscale address, authenticates headers before reading bodies, bounds pending connections and buffer bytes, and never passes the bearer token or listen address to worker processes.
- Each worker runs in a macOS sandbox (`sandbox.sb`): network restricted to localhost MathLink, no writes outside `~/Library` (Wolfram's licence needs it) and its temp request dir, and no reads of keys, mail, messages, documents or this repository. Host symbols are locked in a private context, external contexts are rejected, and functions that reach files, processes, contexts or the network are refused before evaluation.
- A 2D plot of curves and points (`Plot`, `ParametricPlot`, `PolarPlot`, `ContourPlot` of equations, `ListPlot`, plots
  of `NDSolve` solutions) comes back as data, `"plot": {"curves", "x", "y", "aspect"}`, which the app draws in its own
  style as a graph that keeps its code. Any other 2D plot (shaded or filled, colour maps, vector and stream fields,
  complex plots, grids of plots) comes back as two PDFs, `"picture": {"light", "dark"}` in base64, with a clear
  background and the frame and labels in the app's ink. The app sends its colours with each request
  (`"style": {"ink": [light, dark], "palette": [[light, dark], ...]}`); in the dark PDF each palette colour the code
  used is swapped for its dark twin. A mesh of many polygons is rasterised inside the plot range, or PDF viewers show
  seams between them.
- A 3D plot (`Plot3D`, `ParametricPlot3D`, `ContourPlot3D`, `RegionPlot3D`, `SphericalPlot3D`, `VectorPlot3D`,
  `ListPointPlot3D`, `Graphics3D`) comes back as a model, `"model": {"x", "y", "z", "ratios", "box", "axes", "labels",
  "surfaces", "lines", "dots", "solids"}`: surfaces as triangles with Wolfram's normals and any ColorFunction colours,
  lines and points as runs of coordinates, and spheres, cylinders, cones, cuboids, tubes and arrows by kind, each part
  with its colour and the dark twin of a palette colour. Numbers go as base64 little-endian binary (32-bit floats and
  indices, bytes for colours), some 100–350 KB for a surface. The app draws it with SceneKit, box, ticks and labels in
  its ink, and the user turns it. Plots with Rotate, Translate or GeometricTransformation, and 3D plots inside rows or
  grids, are refused with the reason.
- The host leaves each connection open for the app to close once it has read the whole answer, and clears up after two
  minutes. Closing it straight after writing lost the end of large answers over Wi-Fi.

The free Wolfram Engine licence allows only a couple of kernels at once. A test run that is killed can leave its kernel
running and hold a slot ("not activated" errors): `pgrep -fl WolframKernel` shows them.
