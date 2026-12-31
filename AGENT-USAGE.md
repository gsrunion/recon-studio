# Recon Studio — Agent Usage & Exercise Guide

Front-end for Apple's Object Capture reconstruction API (`RealityKit.PhotogrammetrySession`,
on-device only, no network). Two front-ends share one engine and one options model:

- **CLI:** `/Users/steve/Projects/recon-studio/build/recon`
- **GUI:** `/Users/steve/Projects/recon-studio/build/ReconStudio.app`
- **Source:** `/Users/steve/Projects/recon-studio/` (SwiftPM; rebuild: `./build.sh` → release)
- **Docs:** `README.md` (overview), this file (exercise guide)

Verified on: macOS 27.3.1, Apple M5 Pro (20-core GPU), 24 GB. `PhotogrammetrySession`
requires Apple Silicon or a ray-tracing GPU; both front-ends check
`PhotogrammetrySession.isSupported` at runtime and exit with code 2 / show a warning if not.

Device limits observed on this machine: **max 1000 input images, max input image
dimension 16384** (exceeding them yields `invalidSample` warnings, not a crash).

---

## 1. Test data

| Path | What |
|---|---|
| `/Users/steve/Desktop/south-building.zip` | Standard photogrammetry test set: 128 DSLR JPEGs (3072×2304, Panasonic DMC-TZ3) in `south-building/images/`, plus COLMAP ground truth (`sparse/*.txt`, `database.db`) which the app ignores |
| `/tmp/small/images/` | 20-image subset for fast tests. Recreate with: `SRC=<unzipped south-building/images>; mkdir -p /tmp/small/images && ls $SRC/*.JPG \| head -20 \| xargs -I{} cp {} /tmp/small/images/` |
| `/Users/steve/Desktop/south-building-recon/` | A completed reference run (USDZ reduced + poses + PLY + bounds, 227 s) |

The app accepts a **zip** or a **folder**. It auto-detects the directory holding the most
images (jpg/jpeg/png/heic/heif/tif/tiff), so nested layouts and extra non-image files are fine.

## 2. CLI reference

```
recon --input <images.zip|dir> [--output <dir>] [options]
```

Defaults: `--usdz reduced`, `--bounds` on, checkpoint auto (fresh dir per run), everything else off/API-default.

### Configuration flags (→ `PhotogrammetrySession.Configuration`)
| Flag | Values | Notes |
|---|---|---|
| `--feature-sensitivity` | `normal` `high` | high = more landmarks, slower |
| `--sample-ordering` | `unordered` `sequential` | sequential for turntable/rig order |
| `--masking` | flag | honor per-sample object masks |
| `--ignore-bbox` | flag | return all estimable geometry |
| `--checkpoint` | `auto` `none` `<dir>` | dir must be empty & writable |
| `--mesh` | `triangle` `quad` | quad = macOS 15+, DCC-friendly |
| `--custom-polygons` | UInt | for `.custom` detail |
| `--custom-texture-dim` | `1k 2k 4k 8k 16k` | |
| `--custom-maps` | `diffuse,normal,ao,roughness,displacement` / `all` / `none` | |
| `--texture-format` | `png` `jpeg` `jpeg:0.0-1.0` | |

### Request flags (all batched into ONE `process()` call)
| Flag | Output |
|---|---|
| `--usdz d1,d2,...` | `model-<detail>.usdz` per detail; details: `preview reduced medium full raw custom`; `--usdz ""` disables USDZ |
| `--obj [detail]` | OBJ + maps into `obj-<detail>/` — **BROKEN on macOS 27.3, see §6** |
| `--entity [detail]` | in-memory modelEntity (GUI renders it; CLI reports delivery) — **HANGS on macOS 27.3, see §6** |
| `--poses` | `poses.json` — estimated 6DOF poses + intrinsics per sample |
| `--pointcloud` | `pointcloud.ply` (binary LE, colored) |
| `--bounds` / `--no-bounds` | `bounds.json` |

### Geometry flags (→ `Request.Geometry`)
`--crop cx,cy,cz,ex,ey,ez` (capture-volume crop: center + extents), `--scale s`,
`--rotate x,y,z` (euler °), `--translate x,y,z`.

### Other
`--config file.json` (loads full options JSON; later flags override), `--timeout <s>`
(stall watchdog: cancels the session if no outputs event arrives for N seconds, default
240 — this is what unblocks a hung `--entity` run), `--help`.

The CLI prints pre-flight `[!]` warnings when a known-broken request (`--obj`, `--entity`)
is enabled.

### Exit codes
`0` success · `1` failure (bad args/config, request error, unzip fail) · `2` hardware unsupported · `3` stalled (watchdog cancelled the session) · `130` interrupted

### Output stream semantics (stdout)
`[i]` info · `[!]` warning (invalidSample / skippedSample / automaticDownsampling /
stitchingIncomplete — treat as quality signals) · `[…]` per-request progress ·
`[stage] <stage>, ETA <s>` (preProcessing → imageAlignment → pointCloudGeneration →
meshGeneration → textureMapping → optimization) · `[✔]` artifact written ·
final line `Done. Output in <dir>`.

## 3. Exercise matrix (CLI)

Timings on M5 Pro: 20-img preview ≈ 11–30 s; 128-img reduced ≈ 4 min; 128-img medium ≈ 10–15 min.

```bash
cd /Users/steve/Projects/recon-studio

# A. Baseline (fast): subset, preview USDZ
./build/recon -i /tmp/small -o /tmp/t-a --usdz preview --checkpoint none --no-bounds
# expect: [✔] USDZ (preview) + Done; model-preview.usdz > 1 MB

# B. Quad mesh
./build/recon -i /tmp/small -o /tmp/t-b --usdz preview --mesh quad --checkpoint none --no-bounds

# C. Geometry transform (scale/rotate/translate)
./build/recon -i /tmp/small -o /tmp/t-c --usdz preview --scale 2 --rotate 0,90,0 --translate 0,1,0 --checkpoint none --no-bounds

# D. Custom detail spec
./build/recon -i /tmp/small -o /tmp/t-e --usdz custom --custom-polygons 50000 \
  --custom-texture-dim 2k --custom-maps diffuse,normal --texture-format jpeg:0.7 \
  --checkpoint none --no-bounds
# expect: model-custom.usdz; polygon count ≤ 50000 (check with usdcat/usdinfo if available)

# E. Full feature set on the real set (≈4–6 min): multi-detail + QA payloads
./build/recon -i /Users/steve/Desktop/south-building.zip -o /tmp/t-full \
  --usdz reduced,medium --sample-ordering sequential --poses --pointcloud --bounds
# expect: model-reduced.usdz, model-medium.usdz, poses.json (128 entries),
#         pointcloud.ply, bounds.json; no [!] automaticDownsampling

# F. JSON config round-trip
cat > /tmp/opt.json <<'EOF'
{"featureSensitivity":"high","sampleOrdering":"sequential","usdzDetails":["preview"],"posesEnabled":true,"checkpointMode":"none","scale":2.5}
EOF
./build/recon -i /tmp/small -o /tmp/t-f --config /tmp/opt.json
# expect: log line shows sensitivity=high ordering=sequential checkpoint=none

# G. Error paths
./build/recon -i /tmp/does-not-exist.zip -o /tmp/t-g ; echo "exit=$?"   # expect exit=1, unzip fail
./build/recon -i /tmp/small -o /tmp/t-g2 --usdz "" --no-bounds ; echo "exit=$?"  # expect warning "No requests enabled", exit 0
./build/recon -i /tmp/small -o /tmp/t-g3 --bogus-flag ; echo "exit=$?" # expect "unknown args", exit 1

# H. Stall watchdog (entity hang repro, ~2 min): expect pre-flight warning, then
#    "No progress for 30 s — cancelling (watchdog)", "Engine ignored cancellation —
#    abandoning the stalled session.", exit 3
./build/recon -i /tmp/small -o /tmp/t-h --usdz "" --entity preview --checkpoint none --no-bounds --timeout 30; echo "exit=$?"
```

### Artifact validation
```bash
python3 - <<'EOF'
import json, struct, os
d="/tmp/t-full"
p=json.load(open(f"{d}/poses.json")); assert p["count"]==128, p["count"]
assert {"transform_column_major","translation","rotation_axis_angle","intrinsics_row_major","url"} <= set(p["poses"][0]), p["poses"][0].keys()
b=json.load(open(f"{d}/bounds.json")); assert len(b["center"])==3 and len(b["extents"])==3
hdr=open(f"{d}/pointcloud.ply","rb").read(200).split(b"end_header")
assert hdr[0].startswith(b"ply\nformat binary_little_endian"), "bad PLY"
n=int([l for l in hdr[0].split(b"\n") if l.startswith(b"element vertex")][0].split()[-1]); assert n>1000, n
assert os.path.getsize(f"{d}/model-reduced.usdz")>1_000_000
print("ALL ARTIFACT CHECKS PASS")
EOF
```
USDZ sanity: `unzip -l model-*.usdz` should list a `.usda`/`.usdc` + texture images.
Visual: `qlmanage -p model-reduced.usdz` (Quick Look) should show the south building.

## 4. GUI exercise

```bash
open /Users/steve/Projects/recon-studio/build/ReconStudio.app
```

- Header shows "Object Capture supported · max images: 1000, max input dimension: 16384".
- **Drop** `~/Desktop/south-building.zip` anywhere on the window (or Input → Choose…).
  Input line should read `128 images in images`. Output defaults to `<input>.recon` next to the zip.
- Options panel mirrors §2 1:1 (Session / Custom detail spec / Requests / Geometry sections).
  Toggle e.g. `medium` USDZ, enable `poses` + `pointCloud`.
- **Reconstruct** (or ⌘R). Expect: per-request progress bars, stage+ETA line, streaming log
  pane, artifacts list with Reveal/Open buttons when done. Cancel button aborts mid-run
  (log shows "Processing cancelled").
- Enable `modelEntity` request → after completion the **Preview** pane (right) renders the
  textured model with orbit camera (drag to rotate, scroll/pinch zoom). **NOTE: the entity
  request currently hangs on macOS 27.3 (§6); the GUI's stall watchdog cancels it after
  ~4 min of no progress — expect a warning log, not a preview.**
- Log pane "Clear" empties the log; menu `Reconstruct → Run Reconstruction` mirrors the button.

## 5. Programmatic options JSON

`ReconOptions` is Codable; keys (all optional, defaults shown):
```json
{
  "featureSensitivity": "normal", "sampleOrdering": "unordered",
  "objectMaskingEnabled": false, "ignoreBoundingBox": false,
  "checkpointMode": "auto",                  // or "none", or {"mode":"custom","path":"/dir"}, or a bare path string
  "meshPrimitive": "triangle",
  "customDetail": { "maximumPolygonCount": 300000, "textureDimension": "4k",
                    "textureMaps": {"diffuse":true,"normal":true,"ambientOcclusion":true,"roughness":false,"displacement":false},
                    "textureFormat": "jpeg:0.8" },
  "usdzDetails": ["reduced"], "objEnabled": false, "objDetail": "medium",
  "entityEnabled": false, "entityDetail": "reduced",
  "boundsEnabled": true, "pointCloudEnabled": false, "posesEnabled": false,
  "cropEnabled": false, "crop": {"center":[0,0,0],"extents":[1,1,1]},
  "scale": 1.0, "rotationDeg": [0,0,0], "translation": [0,0,0]
}
```

## 6. Known issues / gotchas

- **`--obj` (OBJ-directory modelFile output) is BROKEN** on macOS 27.3:
  `PhotogrammetrySession.Error error 1` (invalidOutput), exit 1 — reproduced standalone and
  batched. USDZ paths unaffected. GUI has the same limitation.
- **A failed request poisons its batch**: if one request errors (e.g. OBJ), sibling requests'
  results may never be delivered — you can lose an otherwise-successful USDZ in the same
  `process()` call and waste the whole GPU run. Do not batch `--obj` with anything.
- **`--entity` (modelEntity request) HANGS** on macOS 27.3: the session stalls near the end
  (~87–100%) and never delivers `.modelEntity` or `.processingComplete` — and the deadlocked
  engine **also ignores `cancel()`**. The CLI stall watchdog (`--timeout`, default 240 s)
  detects it via frozen progress, cancels, waits 30 s grace, then abandons the session and
  exits **3** (verified: `--timeout 45` → "Engine ignored cancellation — abandoning the
  stalled session" → exit 3). The GUI Preview tab depends on this request — treat the
  entity/preview path as broken until Apple fixes it (watchdog unblocks the GUI, log shows
  the warnings).
- `checkpointDirectory`: Apple docs say empty & writable, but a **non-empty dir is accepted**
  on macOS 27.3 (verified: 155 MB of prior checkpoint data reused, exit 0). `auto` mode
  creates a fresh `.checkpoints-<ts>` dir inside the output folder per run (left behind;
  safe to delete).
- Default output dir (no `-o`): `<input-name>.recon` — the input path's extension is
  replaced, e.g. `/tmp/small` → `/tmp/small.recon`, `foo.zip` → `foo.recon`.
- Without depth data in inputs (these DSLR JPEGs have none) the model is **scale-free** —
  bounds.json numbers are in the solver's arbitrary units (measured Umeyama scale vs COLMAP
  ground truth: 2.15× on this set). Use `--scale`/Geometry to fit.
- **`poses.json` intrinsics have mixed units**: `fx/fy` are in **pixels** (matched COLMAP
  within 0.2%), but `cx/cy` are **normalized** (0 = image center), NOT pixels. Do not feed
  them to a pixel-space pipeline as-is.
- `poses.json` poses are the solver's *estimated* cameras (RealityKit coordinate system);
  `intrinsics_row_major` present on macOS 26+. QA tool: `python3 tools/pose_qa.py
  <poses.json> <colmap/sparse/images.txt>` (Umeyama alignment; needs numpy) — on this set:
  RMSE 0.005 m = 0.05% of scene diagonal.
- `--crop` clips geometry but the detail-level polygon budget stays full → output file size
  does not shrink with a tighter crop.
- Benign stderr noise on every run: `usdUtils/assetLocalization … Failed to resolve
  reference @<private>@` — harmless USD bookkeeping from the engine, ignore.
- `[!] automaticDownsampling` means inputs were silently downscaled under memory pressure —
  flag as a quality regression.
- Long runs: keep the machine awake (`caffeinate -i recon …`) for runs > 10 min.
- Do not run two reconstructions concurrently (GPU contention; sessions are heavy).

## 7. Where to look in source

- `Sources/ReconKit/Options.swift` — options model + mapping to the real API (`makeConfiguration`, `makeRequests`, `makeGeometry`)
- `Sources/ReconKit/Runner.swift` — session lifecycle, `outputs` stream handling, PLY/poses/bounds writers
- `Sources/ReconKit/Discovery.swift` — zip extraction (`ditto`) + image-dir detection
- `Sources/recon/main.swift` — CLI arg parsing, pre-flight warnings, progress throttling, watchdog wiring
- `Sources/ReconStudio/` — SwiftUI app (AppModel, OptionsView, PreviewView)
- `tools/pose_qa.py` — poses.json vs COLMAP ground-truth QA (Umeyama alignment)
