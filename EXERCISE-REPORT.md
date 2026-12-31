# Recon Studio — exercise report

Exercised the full CLI option surface per `AGENT-USAGE.md` using the south-building dataset.
Machine: Apple M5 Pro (20-core GPU), 24 GB, macOS 27.3.1. Date: 2026-12-30.
Logs: `/tmp/recon-exercise/*.log` · main artifacts kept at `/tmp/t-full/`.

## Exercise matrix results

| Test | Result | Evidence |
|---|---|---|
| A baseline preview (`--usdz preview`) | ✅ pass | 10.9 s, 2.07 MB USDZ (usdc + png texture) |
| B `--mesh quad` | ✅ pass | verified in usdc: 13,085 quads / 554 tri / 320 pent; file suffixed `_quad.usdc` |
| C `--scale 2 --rotate 0,90,0 --translate 0,1,0` | ✅ pass | USD `rootTransform` matrix encodes exactly scale 2 + 90° Y-rot + (0,1,0) |
| D custom detail spec (`--usdz custom --custom-polygons 50000 --custom-texture-dim 2k --custom-maps diffuse,normal --texture-format jpeg:0.7`) | ✅ pass | 49,999 faces ≤ 50k; 2048×2048 JPEG; exactly diffuse + normal maps |
| E full 128-img run (`--usdz reduced,medium --sample-ordering sequential --poses --pointcloud --bounds`) | ✅ pass | 277.7 s (doc: 4–6 min ✓); all 5 artifacts; **zero `[!]` quality warnings**; doc validation script passes |
| F `--config` JSON round-trip | ✅ pass | `sensitivity=high ordering=sequential checkpoint=none` echoed; later-flag override works |
| G error paths | ✅ pass | missing zip → exit 1; `--usdz ""` → "No requests enabled" + exit 0; bogus flag → "unknown args" + exit 1 |
| extra: `--crop 0,0.5,0,1.5,1.5,1.5` | ✅ pass | `orientedBoundsTransform` encodes the box; mesh bbox clipped to x,z ∈ [−0.75, 0.75] |
| extra: `--masking --ignore-bbox` | ✅ pass | flags reflected in config line; no-op on maskless input (expected) |
| extra: `--checkpoint <dir>` | ✅ pass | 155 MB checkpoint data written to custom dir |
| extra: default output dir (no `-o`) | ⚠️ works, doc mismatch | produced `/tmp/small.recon`, docs say `<input-name>-recon` |
| `--obj` | ❌ broken (known, §6) | `PhotogrammetrySession.Error error 1` (invalidOutput), exit 1 — still broken |
| `--entity` | ❌ **hangs — NOT documented in §6** | see Bug 1 |

## Bugs found

1. **`--entity` hangs forever (undocumented).**
   Neither standalone (`--usdz "" --entity preview`) nor batched with USDZ does the session
   ever deliver `.modelEntity` or `.processingComplete`; progress stalls (~87%, optimization)
   and the CLI waits indefinitely (reproduced twice; killed at 300 s / 120 s).
   Not consumer-side — `main.swift` prints events synchronously; the `session.outputs`
   stream simply never completes. §2 claims "CLI just reports delivery"; delivery never arrives.
   **Suggest:** add to §6 as broken (like OBJ), and/or add a no-progress watchdog/timeout to the CLI.

2. **A broken request poisons the whole batch.**
   `--obj` failed *after* full processing and took the batched default USDZ request down with
   it: exit 1, zero artifacts, ~40 s of GPU work wasted.
   **Suggest:** pre-flight warning for known-broken requests; deliver successful request
   results even when a sibling request errors.

3. **§6 checkpoint claim is wrong.** Docs say the checkpoint dir "must exist, be empty, and be
   writable"; the CLI accepted a non-empty dir (155 MB from a prior run) and succeeded (exit 0).
   **Suggest:** either validate emptiness in the CLI or fix the doc.

4. **Default output dir naming mismatch.** Docs: `<input-name>-recon`; actual for folder input:
   `<name>.recon` (e.g. `/tmp/small.recon`).

## Doc / UX nits

- **Progress spam:** a 10 s run emits ~270 lines (one `[…]` + one `[stage]` line per tick).
  Use `\r` in-place updates or throttle to stage changes / 5% increments.
- **USD stderr noise:** `usdUtils/assetLocalization … Failed to resolve reference @<private>@`
  appears on every run — benign but alarming; suppress or document as harmless.
- **`intrinsics_row_major` has mixed units:** fx/fy are in pixels (2565 vs COLMAP 2559.68,
  0.2% off), but cx/cy are **normalized** (all exactly 0 = image center), not pixels.
  Undocumented and easy to mis-consume.
- `[stage] ?` appears once per run (unknown stage name at a stage transition).
- G1 stderr/stdout interleave prints `error: unzip failed` *before* the `Unzipping …` line.
- `--crop` clips geometry but the detail-level polygon budget stays full → output file size
  unchanged; worth a doc note.
- Preview timings measured ~11 s, not the documented 20–30 s (docs conservative — fine).
- Checkpoint `auto` dir left behind as documented ✓ (also created even for the no-requests early-exit path).

## QA highlight: poses vs COLMAP ground truth

Per §6's "intended use", `poses.json` from the full run was diffed against
`sparse/images.txt` (COLMAP) using Umeyama similarity alignment (self-tested to 1e-15):

- 128/128 cameras matched by filename
- **RMSE 0.005 m = 0.05% of the 10.8 m scene diagonal** (median 5 mm, max 8 mm) — pose quality is excellent
- Recovered scale factor 2.15 confirms the documented scale-free behavior
- fx 2565 px vs COLMAP 2559.68 (0.2%); cx/cy = 0 → normalized principal point (see nit above)

Script: `/tmp/recon-exercise/pose_qa.py` — **worth shipping in the repo** as a QA tool,
since the docs recommend this workflow but provide no tool.

## Not exercised

- **GUI (§4):** app launches (process verified), but visual verification was impossible from
  this session (headless model, no accessibility access for automation). Recommend a manual
  pass of §4, especially the `modelEntity` preview path — entity requests hang in the CLI,
  so the GUI entity path deserves extra scrutiny.
- Checkpoint *resume* after interruption (would need a mid-run kill).
- GUI Cancel button (GUI-only).

---

## Re-verification after author fixes (same day, 21:26 build)

All findings addressed; re-tested empirically against the rebuilt binary:

| Finding | Fix | Verified |
|---|---|---|
| `--entity` hangs forever | Stall watchdog `--timeout <s>` (default 240), new exit code 3; §6 documents the hang incl. `cancel()` being ignored by the engine | ✅ test H: pre-flight `[!]`, "No progress for 30 s — cancelling", "Engine ignored cancellation — abandoning", **exit 3** |
| `--obj` poisons batch, no warning | Pre-flight `[!]` warning naming the risk; §6 documents batch poisoning | ✅ warning prints before any work; failure behavior unchanged (engine limitation) |
| §6 checkpoint "must be empty" wrong | Doc corrected: non-empty dir accepted on macOS 27.3 | ✅ doc now matches observed behavior |
| Default output dir mismatch | Doc corrected to `<input>.recon` (extension replaced) | ✅ `small.zip → /tmp/small.recon` |
| Progress spam (~270 lines) | Throttled | ✅ 38 lines for the same 10 s run (21 progress ticks) |
| `[stage] ?` | Fixed | ✅ 0 occurrences |
| USD stderr noise | Documented as benign (§6); reduced to 2 lines/run | ✅ |
| G1 stderr/stdout order | Fixed | ✅ `Unzipping …` now precedes `error:` |
| intrinsics mixed units | Documented (§6 + code comment in tool) | ✅ |
| pose QA tool not shipped | `tools/pose_qa.py` added | ⚠️ **shipped with the buggy Umeyama** (transposed `R = U S Vᵀ`, scale off by n) → reported 33.9% RMSE. **Fixed in-place** (`cov = A0ᵀB0`, `R = V S Uᵀ`, scale ÷ σₓ²); now reports the correct **0.005 m = 0.05%**, scale 2.150 |

Remaining (not verifiable headless): GUI watchdog behavior; GUI entity/preview path (docs mark it broken pending Apple fix).
