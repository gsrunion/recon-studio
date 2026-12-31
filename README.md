# Recon Studio

[![CI](https://github.com/gsrunion/recon-studio/actions/workflows/ci.yml/badge.svg)](https://github.com/gsrunion/recon-studio/actions/workflows/ci.yml)

Apple **Object Capture** (`PhotogrammetrySession`) front-end for macOS: drop in a zip (or
folder) of photos, get a textured 3D model. Exposes every lever the reconstruction API
offers — `Configuration`, `Request` types, all six detail levels + `.custom` specs, and
`Request.Geometry` crop/transform. Built with the local RealityKit API only — everything
runs on-device, no Apple services involved.

Ships as a **GUI app** (`ReconStudio.app`) and a **CLI** (`recon`) sharing the same engine
(`Sources/ReconKit`).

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
