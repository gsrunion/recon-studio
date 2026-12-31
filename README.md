# Recon Studio

[![CI](https://github.com/gsrunion/recon-studio/actions/workflows/ci.yml/badge.svg)](https://github.com/gsrunion/recon-studio/actions/workflows/ci.yml)

Apple **Object Capture** (`PhotogrammetrySession`) front-end for macOS: drop in a zip (or
folder) of photos, get a textured 3D model. Exposes every lever the reconstruction API
offers — `Configuration`, `Request` types, all six detail levels + `.custom` specs, and
`Request.Geometry` crop/transform. Built with the local RealityKit API only — everything
runs on-device, no Apple services involved.

Ships as a **GUI app** (`ReconStudio.app`), a **CLI** (`recon`), and a **daemon** (`recon serve`,
HTTP API) — all three share the same engine (`Sources/ReconKit`).

## Build

```sh
./build.sh            # release → build/ReconStudio.app + build/recon
```

Requires macOS 15+ on Apple Silicon (or a ray-tracing GPU); `PhotogrammetrySession.isSupported`
is checked at runtime and shown in the app header.

## GUI

Drag a `*.zip` or folder of images anywhere onto the window (or Choose…). The app unzips
to a temp dir and auto-detects the directory holding the images (so `foo/images/` inside
the archive is fine; COLMAP-style extras are ignored).

Options panel maps 1:1 to the API:

| UI section | API |
|---|---|
| Session — Configuration | `featureSensitivity`, `sampleOrdering`, `isObjectMaskingEnabled`, `ignoreBoundingBox`, `checkpointDirectory`, `meshPrimitive` |
| Custom detail spec | `customDetailSpecification`: `maximumPolygonCount`, `maximumTextureDimension` (1k–16k), `outputTextureMaps`, `textureFormat` (PNG / JPEG quality) |
| Requests | `.modelFile` USDZ (any detail levels, batched), `.modelFile` OBJ-directory, `.modelEntity` (live orbit preview in-app), `.bounds`, `.pointCloud` (→ PLY), `.poses` (→ JSON with estimated intrinsics) |
| Geometry | `Request.Geometry`: capture-volume crop (center/extents) + root transform (scale / euler rotation / translation) |

All enabled requests go into **one `process()` call** (Apple's guidance — the engine
shares computation). The log pane streams the full `Output` sequence: per-request
progress, processing stage + ETA, `invalidSample`, `skippedSample`,
`automaticDownsampling`, `stitchingIncomplete`, errors.

Outputs land in the chosen output folder: `model-<detail>.usdz`, `obj-<detail>/`,
`bounds.json`, `pointcloud.ply`, `poses.json`.

## CLI

```sh
recon --input south-building.zip --output out/ \
      --usdz reduced,medium \
      --sample-ordering sequential \
      --poses --pointcloud --bounds
```

`recon --help` lists every flag (same knobs as the GUI, plus `--config options.json`).

## API / daemon

Run the engine as a local HTTP daemon — every operation exposed as JSON:

```sh
recon serve                        # defaults: http://127.0.0.1:8732, no auth
recon serve --token secret         # require: Authorization: Bearer secret
recon serve --help                 # full endpoint list + options
```

| Endpoint | Purpose |
|---|---|
| `GET /health` | liveness (always open, even with a token) |
| `GET /status` | hardware support + limits, job counts, uptime |
| `GET /options/schema` | enum values + default options JSON |
| `POST /jobs` | `{"input": path, "output": dir?, "options": {…}, "timeout": s?}` → `202` + job |
| `GET /jobs` | list all jobs |
| `GET /jobs/<id>` | status, per-request progress, stage/ETA, artifacts |
| `GET /jobs/<id>?since=N` | job + event log from seq `N` (poll for a live log) |
| `POST /jobs/<id>/cancel` | cancel a queued/running job |
| `DELETE /jobs/<id>` | forget a finished job (outputs kept on disk) |
| `GET /jobs/<id>/files[/<name>]` | list / download output files (USDZ, PLY, JSON…) |

The `options` object is exactly the same JSON as the CLI's `--config` file. Inputs are
paths on the daemon's machine; jobs run one at a time by default (`--max-concurrent`).

```sh
# submit a job, then follow its event log
curl -s -X POST -d '{"input":"~/photos.zip","options":{"usdzDetails":["reduced"],"posesEnabled":true}}' \
     http://127.0.0.1:8732/jobs
curl -s "http://127.0.0.1:8732/jobs/<id>?since=0"
```

## Notes / gotchas (from the research doc, encoded in the app)

- **macOS 27.3 bugs:** OBJ-directory output fails (`invalidOutput`) and can poison its
  request batch; `modelEntity` requests hang (never complete) — a stall watchdog
  (`--timeout`, default 240 s) cancels them. Both flagged in the UI and CLI pre-flight.
- `checkpointDirectory` must be writable → "auto" mode creates a fresh one per run.
- `.preview/.medium/.full/.raw/.custom` are macOS-only detail levels (this is a Mac app).
- `automaticDownsampling` / `skippedSample` are surfaced as warnings — silent quality loss.
- Poses are the solver's *estimated* poses (you cannot inject known poses); `poses.json`
  includes estimated intrinsics (macOS 26+, fx/fy in px, cx/cy normalized) — QA against
  COLMAP ground truth with `tools/pose_qa.py`.
- Without depth data the model is scale-free; use Geometry scale or a measured reference object.
