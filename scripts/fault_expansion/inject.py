"""GX base and C2 fault injection for the fault expansion (prereg section 실행, 수정 1).

  inject.py RAW OUT KEY MAG     OUT/{2d,3d} pose-replay inputs (Halpe26 2D with feet, mocap 3D) for every clip of the key's
                                exercise in judge-eval index_faults.json; KEY=base, MAG=0 writes the un-injected GX inputs.
RAW = extracted Fit3D train root (rep_ann.json, joints3d_25, camera_parameters only; no videos/images are read).
Fit3D 25 joints: H36M17 (FIT3D_TO_H36M) + feet 17,18 (left) 19,20 (right) = two forefoot points per foot; no heel.
Heel (Halpe26 24/25) is synthesised: ankle - 0.3 (big toe - ankle).
"""
import json, os, sys
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'judge_eval'))
from fit3d_gt import FIT3D_TO_H36M, COCO, LEFT_COCO, RIGHT_COCO, FPS_APP, cam_RT, project, picks, rodrigues, unit  # noqa: E402

EV = os.path.expanduser('~/bpt-runs/judge-eval-20261120')
RAW_NAME = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row'}
KEY_EX = {'squat_heel_rise': 'squat', 'squat_stance_width': 'squat', 'squat_torso_shin': 'squat', 'squat_above_parallel': 'squat',
          'pushup_elbow_flare': 'pushup', 'pushup_hand_width': 'pushup', 'pushup_hand_under_shoulder': 'pushup',
          'row_leg_drive': 'barbell_row', 'row_shrug': 'barbell_row', 'row_setup_upright': 'barbell_row',
          'row_grip_width': 'barbell_row', 'row_stance_width': 'barbell_row', 'row_bar_path': 'barbell_row'}
UPPER = list(range(7, 17))


def load(raw, subj, ex, cam):
    sd = f'{raw}/train/{subj}'
    A = np.array(json.load(open(f'{sd}/joints3d_25/{ex}.json'))['joints3d_25'], float)
    J, F = A[:, FIT3D_TO_H36M], A[:, 17:21]  # F: L a, L b, R a, R b
    # big toe = the forefoot point farther from its ankle (left ankle = H36M 6, right = 3)
    L = [0, 1] if np.mean(np.linalg.norm(F[:, 1] - J[:, 6], axis=1)) >= np.mean(np.linalg.norm(F[:, 0] - J[:, 6], axis=1)) else [1, 0]
    R = [2, 3] if np.mean(np.linalg.norm(F[:, 3] - J[:, 3], axis=1)) >= np.mean(np.linalg.norm(F[:, 2] - J[:, 3], axis=1)) else [3, 2]
    F = F[:, [L[1], R[1], L[0], R[0]]]  # L big, R big, L small, R small (Halpe26 20..23 order)
    c = json.load(open(f'{sd}/camera_parameters/{cam}/{ex}.json'))
    ann = json.load(open(f'{sd}/rep_ann.json'))[ex]
    return J, F, c, ann


def write(J, F, c, name, ex_raw, out2d, out3d):
    R, T = cam_RT(c)
    k, src = picks(len(J))
    Jw, Fw = J[src], F[src]
    heel = np.stack([Jw[:, 6] - 0.3 * (Fw[:, 0] - Jw[:, 6]), Jw[:, 3] - 0.3 * (Fw[:, 1] - Jw[:, 3])], 1)
    extra = np.concatenate([Jw[:, [10, 9, 0]], Fw, heel], 1)  # Halpe26 17..25
    Xc, Ec = (Jw - T) @ R.T, (extra - T) @ R.T
    uv, ue = project(Xc, c), project(Ec, c)
    head = (uv[:, 9] + uv[:, 10]) / 2
    dl = np.linalg.norm(Xc[:, 11], axis=1) + np.linalg.norm(Xc[:, 4], axis=1)
    dr = np.linalg.norm(Xc[:, 14], axis=1) + np.linalg.norm(Xc[:, 1], axis=1)
    rows2, rows3 = [], []
    for t in range(len(k)):
        near = LEFT_COCO if dl[t] <= dr[t] else RIGHT_COCO
        cells = [str(t), f'{k[t] / FPS_APP:.4f}', '', '0']
        for j, h in enumerate(COCO):
            x, y = (head[t] if h is None else uv[t, h])
            conf = 0.9 if (j in LEFT_COCO | RIGHT_COCO and j not in near) else 1.0
            cells += [f'{x:.4f}', f'{y:.4f}', f'{conf:.4f}']
        for e in range(9):
            cells += [f'{ue[t, e, 0]:.4f}', f'{ue[t, e, 1]:.4f}', '1.0000']
        rows2.append(','.join(cells))
        rows3.append(','.join([str(t)] + [f'{v:.6f}' for v in (Xc[t] - Xc[t, 0]).reshape(-1)]))
    h2 = 'frame,time,status,rep,' + ','.join(f'j{j}_x,j{j}_y,j{j}_c' for j in range(26))
    h3 = 'frame,' + ','.join(f'j{j}_{a}' for j in range(17) for a in 'xyz')
    open(f'{out2d}/{name}_{ex_raw}_mhalpe26.csv', 'w').write(h2 + '\n' + '\n'.join(rows2) + '\n')
    open(f'{out3d}/{name}_gt3d.csv', 'w').write(h3 + '\n' + '\n'.join(rows3) + '\n')


def inject(J, F, ann, up, key, mag):
    """(J', F', 0-based target truth reps). Weight w = sin^2 within each rep; 'const' keys use 1 on every rep frame."""
    n = len(J)
    w = np.zeros(n); rep = np.full(n, -1)
    for r, (a, b) in enumerate(zip(ann, ann[1:])):
        t = np.arange(a, b + 1); w[t] = np.sin(np.pi * (t - a) / max(b - a, 1)) ** 2; rep[t] = r
    const = key in ('squat_stance_width', 'pushup_hand_width', 'pushup_hand_under_shoulder', 'row_setup_upright',
                    'row_grip_width', 'row_stance_width')
    on = rep >= 0
    if const: on = np.ones(n, bool)  # setup shifts hold for the whole clip (수정 3: rep-only shifts missed the first top)
    W = np.where(on, 1.0, 0.0) if const else w
    J2, F2 = J.copy(), F.copy()
    lr = unit(((J[:, 4] - J[:, 1]) + (J[:, 11] - J[:, 14])) / 2); lr = unit(lr - np.outer(lr @ up, up))  # towards the left
    fwd = unit(np.cross(J[:, 4] - J[:, 1], up))
    trunk = J[:, 8] - J[:, 0]; L = np.linalg.norm(trunk, axis=1); a = trunk / L[:, None]
    k_up = unit(np.cross(trunk, up))  # +angle rotates the trunk towards up
    start = {r: (J[s], F[s]) for r, s in enumerate(ann[:-1])}
    for t in np.where(on)[0]:
        ww = W[t]
        if key == 'squat_heel_rise':
            for ank, toe in ((6, 0), (3, 1)):
                v = J[t, ank] - F[t, toe]
                J2[t, ank] = F[t, toe] + rodrigues(v, unit(np.cross(v, up)), np.array(np.radians(mag) * ww))
        elif key in ('squat_stance_width', 'row_stance_width'):
            mid = (J[t, 3] + J[t, 6]) / 2
            for ank, kn, feet in ((6, 5, (0, 2)), (3, 2, (1, 3))):
                d = mag * ww * ((J[t, ank] - mid) @ lr[t]) * lr[t]
                J2[t, ank] -= d; J2[t, kn] -= 0.5 * d; F2[t, list(feet)] -= d
        elif key in ('pushup_hand_width', 'row_grip_width'):
            mid = (J[t, 13] + J[t, 16]) / 2
            for wr, el in ((13, 12), (16, 15)):
                d = mag * ww * ((J[t, wr] - mid) @ lr[t]) * lr[t]
                J2[t, wr] -= d; J2[t, el] -= 0.5 * d
        elif key == 'pushup_hand_under_shoulder':
            h = unit(trunk[t] - (trunk[t] @ up) * up)
            for wr, el in ((13, 12), (16, 15)):
                J2[t, wr] += mag / 100 * ww * h; J2[t, el] += 0.5 * mag / 100 * ww * h
        elif key == 'row_bar_path':
            for wr, el in ((13, 12), (16, 15)):
                J2[t, wr] += mag / 100 * ww * fwd[t]; J2[t, el] += 0.5 * mag / 100 * ww * fwd[t]
        elif key in ('row_setup_upright', 'squat_torso_shin'):
            th = np.radians(mag) * ww * (1 if key == 'row_setup_upright' else -1)
            J2[t, UPPER] = J[t, 0] + rodrigues(J[t, UPPER] - J[t, 0], np.broadcast_to(k_up[t], (10, 3)), np.full(10, th))
        elif key == 'squat_above_parallel':
            s0, f0 = start[rep[t]]
            J2[t] = s0 + (1 - mag * ww) * (J[t] - s0); F2[t] = f0 + (1 - mag * ww) * (F[t] - f0)
        elif key == 'pushup_elbow_flare':
            for sh, el, wr, side in ((11, 12, 13, 1), (14, 15, 16, -1)):
                axis = unit(J[t, wr] - J[t, sh]); v = J[t, el] - J[t, sh]
                cand = [rodrigues(v, axis, np.array(s * np.radians(mag) * ww)) for s in (1, -1)]
                J2[t, el] = J[t, sh] + max(cand, key=lambda c: side * (c @ lr[t]))
        elif key == 'row_leg_drive':
            for hp, kn, an in ((1, 2, 3), (4, 5, 6)):
                d = unit(J[t, an] - J[t, hp]); p = J[t, hp] + ((J[t, kn] - J[t, hp]) @ d) * d
                J2[t, kn] = J[t, kn] + mag * ww * (p - J[t, kn])
        elif key == 'row_shrug':
            for j in (11, 12, 13, 14, 15, 16):
                J2[t, j] = J[t, j] + mag * ww * L[t] * a[t]
        elif key != 'base':
            raise SystemExit(f'unknown key {key}')
    k9 = np.ones(9) / 9
    sm = lambda D: np.apply_along_axis(lambda x: np.convolve(np.pad(x, 4, mode='edge'), k9, mode='valid'), 0, D)
    return J + sm(J2 - J), F + sm(F2 - F), list(range(len(ann) - 1))


def main(raw, out, key, mag):
    idx = json.load(open(f'{EV}/fit3d/index_faults.json'))
    ex = 'squat' if key == 'base' else KEY_EX[key]
    os.makedirs(f'{out}/2d', exist_ok=True); os.makedirs(f'{out}/3d', exist_ok=True)
    meta = {}
    for name, m in idx.items():
        if m['exercise'] != ex and not (key == 'base' and m['exercise'] in RAW_NAME.values()): continue
        J, F, c, ann = load(raw, m['subject'], m['exercise'], m['cam'])
        J2, F2, targets = inject(J, F, ann, np.array(m['up']), key, float(mag))
        write(J2, F2, c, name, RAW_NAME['row' if m['app_exercise'] == 'row' else m['app_exercise']], f'{out}/2d', f'{out}/3d')
        meta[name] = targets
    json.dump(meta, open(f'{out}/targets.json', 'w'))


def _selftest():
    J = np.zeros((20, 17, 3)); F = np.zeros((20, 4, 3)); up = np.array([0, 0, 1.])
    J[:, 4] = [0, .1, 1]; J[:, 1] = [0, -.1, 1]; J[:, 11] = [0, .2, 1.5]; J[:, 14] = [0, -.2, 1.5]; J[:, 8] = [0, 0, 1.5]
    J[:, 6] = [0, .2, 0]; J[:, 3] = [0, -.2, 0]; F[:, 0] = [.2, .2, 0]; F[:, 1] = [.2, -.2, 0]
    J2, F2, _ = inject(J, F, [0, 19], up, 'squat_stance_width', 0.5)
    assert np.linalg.norm(J2[10, 6] - J2[10, 3]) < 0.4 - 0.1  # narrower
    J2, _, _ = inject(J, F, [0, 19], up, 'squat_heel_rise', 20)
    assert J2[10, 6, 2] > 0.01  # ankle up
    print('selftest ok')


if __name__ == '__main__':
    if sys.argv[1] == 'selftest': _selftest()
    else: main(*sys.argv[1:5])
