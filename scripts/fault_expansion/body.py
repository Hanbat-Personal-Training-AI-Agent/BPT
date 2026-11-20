"""Fit3D per-subject GT 'personal body' (upper bound) from the mocap joints (joints3d_25 -> H36M17, metres).

  body.py RAW OUT.json  {"byClip": {"<subj>_": {"segments": {16 H36M segments + shoulder_width + hip_width, cm}}}}
Median over every frame of the subject's squat, pushup and barbell_row (same definitions as server/calibration_modal/body.py).
"""
import glob, json, os, sys
import numpy as np

JOINTS = ["pelvis", "right_hip", "right_knee", "right_ankle", "left_hip", "left_knee", "left_ankle", "spine", "thorax", "neck",
          "head", "left_shoulder", "left_elbow", "left_wrist", "right_shoulder", "right_elbow", "right_wrist"]
PARENTS = [-1, 0, 1, 2, 0, 4, 5, 0, 7, 8, 9, 8, 11, 12, 8, 14, 15]


def lengths(J):
    seg = {f'{JOINTS[p]}-{JOINTS[c]}': J[:, c] - J[:, p] for c, p in enumerate(PARENTS) if p >= 0}
    seg['shoulder_width'] = J[:, 11] - J[:, 14]
    seg['hip_width'] = J[:, 4] - J[:, 1]
    return {k: np.linalg.norm(v, axis=1) * 100 for k, v in seg.items()}


FIT3D_TO_H36M = [0, 4, 5, 6, 1, 2, 3, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]


def main(raw, out):
    by = {}
    for f in sorted(glob.glob(f'{raw}/train/*/joints3d_25/*.json')):
        subj, ex = f.split('/')[-3], os.path.basename(f)[:-5]
        if ex not in ('squat', 'pushup', 'barbell_row'): continue
        J = np.array(json.load(open(f))['joints3d_25'], float)[:, FIT3D_TO_H36M]
        for k, v in lengths(J).items(): by.setdefault(subj, {}).setdefault(k, []).append(v)
    res = {'byClip': {f'{s}_': {'segments': {k: round(float(np.median(np.concatenate(v))), 2) for k, v in d.items()}}
                      for s, d in by.items()}}
    json.dump(res, open(out, 'w'), indent=1)
    for s, d in res['byClip'].items():
        g = d['segments']; print(s, 'shoulder', g['shoulder_width'], 'hip', g['hip_width'], 'thigh', g['left_hip-left_knee'])


if __name__ == '__main__':
    assert abs(lengths(np.array([[[0, 0, 0]] * 17], float) + np.eye(17, 3)[None])['hip_width'][0]) >= 0  # shape smoke
    main(sys.argv[1], sys.argv[2])
