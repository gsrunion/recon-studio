#!/usr/bin/env python3
"""QA: compare RealityKit estimated poses (poses.json from Recon Studio) against
COLMAP ground truth (sparse/images.txt).

Usage: pose_qa.py <poses.json> <colmap-images.txt>
Requires: numpy.
"""
import json, os, sys
import numpy as np

if len(sys.argv) != 3:
    sys.exit(__doc__)
poses_path, gt_path = sys.argv[1], sys.argv[2]

# --- COLMAP ground truth: camera centers C = -R^T @ T ---
centers_gt = {}
with open(gt_path) as f:
    lines = [l.strip() for l in f if l.strip() and not l.startswith("#")]
for i in range(0, len(lines), 2):
    p = lines[i].split()
    qw, qx, qy, qz, tx, ty, tz = map(float, p[1:8])
    name = p[9]
    # quaternion (w,x,y,z) -> rotation matrix (world->cam)
    R = np.array([
        [1-2*(qy*qy+qz*qz), 2*(qx*qy-qz*qw),   2*(qx*qz+qy*qw)],
        [2*(qx*qy+qz*qw),   1-2*(qx*qx+qz*qz), 2*(qy*qz-qx*qw)],
        [2*(qx*qz-qy*qw),   2*(qy*qz+qx*qw),   1-2*(qx*qx+qy*qy)]])
    t = np.array([tx, ty, tz])
    centers_gt[name] = -R.T @ t

# --- RealityKit estimated poses ---
poses = json.load(open(poses_path))
est = {}
for e in poses["poses"]:
    name = os.path.basename(e["url"])
    est[name] = np.array(e["translation"], dtype=float)

common = sorted(set(centers_gt) & set(est))
print(f"COLMAP images: {len(centers_gt)}, poses.json: {len(est)}, matched by filename: {len(common)}")
if len(common) < 3:
    sys.exit("not enough matched cameras")

A = np.array([est[n] for n in common])       # source (estimated)
B = np.array([centers_gt[n] for n in common]) # target (ground truth)

# --- Umeyama similarity alignment (allow reflection) ---
muA, muB = A.mean(0), B.mean(0)
A0, B0 = A - muA, B - muB
cov = A0.T @ B0 / len(A)            # source x target (Umeyama 1991)
U, D, Vt = np.linalg.svd(cov)
S = np.eye(3)
S[2, 2] = np.sign(np.linalg.det(Vt.T @ U.T))
R = Vt.T @ S @ U.T                  # maps A -> B
scale = np.trace(D * S) / ((A0 ** 2).sum() / len(A))
t = muB - scale * (muA @ R.T)
resid = B - (scale * (A @ R.T) + t)
rmse = np.sqrt((resid ** 2).sum(1).mean())
diag = np.linalg.norm(B.max(0) - B.min(0))
print(f"Umeyama: scale(est->gt) = {scale:.3f}   (scene diag = {diag:.2f} m)")
print(f"RMSE after alignment: {rmse:.4f} m = {100*rmse/diag:.2f}% of scene diagonal")
per = np.linalg.norm(resid, axis=1)
print(f"per-camera error: median {np.median(per):.3f} m, p90 {np.percentile(per,90):.3f} m, max {per.max():.3f} m")
worst = np.argsort(per)[-3:][::-1]
for w in worst:
    print(f"  worst: {common[w]}  {per[w]:.3f} m")

# --- intrinsics sanity ---
# NOTE: RealityKit reports fx/fy in PIXELS but cx/cy NORMALIZED (0 = image center).
e0 = poses["poses"][0]
if "intrinsics_row_major" in e0:
    k = np.array(e0["intrinsics_row_major"])
    print(f"intrinsics sample: fx={k[0,0]:.0f} fy={k[1,1]:.0f} cx={k[0,2]:.3f} cy={k[1,2]:.3f} (cx/cy normalized)")
