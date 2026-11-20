"""Fit3D -> pose-replay inputs for the judgement-accuracy evaluation (docs/results/judge_accuracy_20261120_prereg.md).

  prep  RAW OUT          30 fps videos (ffmpeg fps=30), per-clip GT 2D CSV + GT 3D CSV, index.json
  fault RAW OUT KEY MAG  the same GT CSVs with a fault injected into the world-space joints (section C)

RAW = extracted Fit3D train root (train/<subj>/{rep_ann.json, joints3d_25, camera_parameters, videos}).
Clip name = <subj>_<exercise>_<cam>. GT 3D: X_cam = R (X - T), pelvis-relative (XS convention: x right, y down,
z away). GT 2D: Fit3D projection with distortion; COCO17 from H36M17, eyes/ears = mid(nose 9, head 10).
Aggregates only leave this machine; no images are opened.
"""
import json, os, subprocess, sys
import numpy as np

FIT3D_TO_H36M = [0, 4, 5, 6, 1, 2, 3, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]  # scripts/eval_3d_angles.py
EXERCISES = {'squat': 'squat', 'pushup': 'pushup', 'diamond_pushup': 'pushup', 'barbell_row': 'row',
             'barbell_dead_row': 'row', 'deadlift': 'deadlift'}
FPS_SRC, FPS_APP = 50, 30
# COCO17 <- H36M17 (None = head midpoint)
COCO = [9, None, None, None, None, 11, 14, 12, 15, 13, 16, 4, 1, 5, 2, 6, 3]
LEFT_COCO = {1, 3, 5, 7, 9, 11, 13, 15}
RIGHT_COCO = {2, 4, 6, 8, 10, 12, 14, 16}


def load_clip(raw, subj, ex):
    sd = f'{raw}/train/{subj}'
    J = np.array(json.load(open(f'{sd}/joints3d_25/{ex}.json'))['joints3d_25'], float)[:, FIT3D_TO_H36M]
    cams = {}
    cdir = f'{sd}/camera_parameters'
    for cam in sorted(os.listdir(cdir)) if os.path.isdir(cdir) else []:
        p = f'{cdir}/{cam}/{ex}.json'
        if os.path.exists(p) and os.path.exists(f'{sd}/videos/{cam}/{ex}.mp4'):
            cams[cam] = json.load(open(p))
    ann = json.load(open(f'{sd}/rep_ann.json')).get(ex)
    return J, cams, ann


def cam_RT(c):
    return np.array(c['extrinsics']['R'], float), np.array(c['extrinsics']['T'], float).reshape(3)


def project(Xc, c):
    """Fit3D (imar tools) projection with distortion, camera-space points [..., 3] -> pixels [..., 2]."""
    i = c['intrinsics_w_distortion']
    f, cc = np.array(i['f'], float).reshape(2), np.array(i['c'], float).reshape(2)
    k, p = np.array(i['k'], float).reshape(3), np.array(i['p'], float).reshape(2)[[1, 0]]
    x = Xc[..., :2] / Xc[..., 2:3]
    r2 = np.sum(x ** 2, -1)
    radial = 1 + k[0] * r2 + k[1] * r2 ** 2 + k[2] * r2 ** 3
    tan = x @ p
    xx = x * (tan + radial)[..., None] + r2[..., None] * p
    return f * xx + cc


def world_up(cams):
    up = -np.mean([cam_RT(c)[0][1] for c in cams.values()], 0)
    return up / np.linalg.norm(up)


def view_angle(J, R, T, up):
    lr = ((J[:, 14] - J[:, 11]) + (J[:, 1] - J[:, 4])) / 2
    lr -= np.outer(lr @ up, up)
    ray = J[:, 0] - T; ray -= np.outer(ray @ up, up)
    cos = np.abs(np.sum(ray * lr, 1)) / (np.linalg.norm(ray, axis=1) * np.linalg.norm(lr, axis=1))
    return float(np.median(np.degrees(np.arccos(np.clip(cos, 0, 1)))))


def picks(n_src):
    """30 fps frame k -> source frame round(50 k / 30) (ffmpeg fps=30 keeps the nearest frame)."""
    k = np.arange(int(np.floor((n_src - 1) * FPS_APP / FPS_SRC)) + 1)
    return k, np.minimum(np.round(k * FPS_SRC / FPS_APP).astype(int), n_src - 1)


def write_csvs(J, c, name, exercise_raw, out2d, out3d):
    """GT 2D (pose-replay keypoint CSV, COCO17) and GT 3D (--gt3d-dir CSV) at 30 fps."""
    R, T = cam_RT(c)
    k, src = picks(len(J))
    Jw = J[src]
    Xc = (Jw - T) @ R.T
    uv = project(Xc, c)
    head = (uv[:, 9] + uv[:, 10]) / 2
    # near side = the side whose shoulder+hip are closer to the camera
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
        rows2.append(','.join(cells))
        rel = Xc[t] - Xc[t, 0]
        rows3.append(','.join([str(t)] + [f'{v:.6f}' for v in rel.reshape(-1)]))
    h2 = 'frame,time,status,rep,' + ','.join(f'j{j}_x,j{j}_y,j{j}_c' for j in range(17))
    h3 = 'frame,' + ','.join(f'j{j}_{a}' for j in range(17) for a in 'xyz')
    open(f'{out2d}/{name}_{exercise_raw}_mhalpe26.csv', 'w').write(h2 + '\n' + '\n'.join(rows2) + '\n')
    open(f'{out3d}/{name}_gt3d.csv', 'w').write(h3 + '\n' + '\n'.join(rows3) + '\n')


RAW_NAME = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row', 'deadlift': 'deadlift'}


def prep(raw, out, subjects=None):
    os.makedirs(f'{out}/video30', exist_ok=True); os.makedirs(f'{out}/G2d', exist_ok=True); os.makedirs(f'{out}/G3d', exist_ok=True)
    idx = {}
    for subj in sorted(os.listdir(f'{raw}/train')):
        if subjects and subj not in subjects: continue
        for ex, app in EXERCISES.items():
            if not os.path.exists(f'{raw}/train/{subj}/joints3d_25/{ex}.json'): continue
            J, cams, ann = load_clip(raw, subj, ex)
            if not cams or not ann: continue
            up = world_up(cams)
            for cam, c in cams.items():
                name = f'{subj}_{ex}_{cam}'
                R, T = cam_RT(c)
                v = f'{out}/video30/{name}.mp4'
                if not os.path.exists(v):
                    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', f'{raw}/train/{subj}/videos/{cam}/{ex}.mp4',
                                    '-vf', 'fps=30', '-c:v', 'libx264', '-crf', '12', '-pix_fmt', 'yuv420p', v], check=True)
                write_csvs(J, c, name, RAW_NAME[app], f'{out}/G2d', f'{out}/G3d')
                idx[name] = {'subject': subj, 'exercise': ex, 'app_exercise': app, 'cam': cam, 'frames_src': len(J),
                             'rep_ann': ann, 'truth_reps': len(ann) - 1, 'view_deg': round(view_angle(J, R, T, up), 1),
                             'up': up.tolist()}
                print(name, idx[name]['view_deg'], flush=True)
    old = json.load(open(f'{out}/index.json')) if os.path.exists(f'{out}/index.json') else {}
    json.dump({**old, **idx}, open(f'{out}/index.json', 'w'), indent=1)


# ---------- section C: fault injection (world space, H36M17 order) ----------
def rodrigues(v, k, th):
    """Rotate vectors v [...,3] about unit axes k [...,3] by th [...] radians."""
    th = th[..., None]
    return v * np.cos(th) + np.cross(k, v) * np.sin(th) + k * np.sum(k * v, -1, keepdims=True) * (1 - np.cos(th))


def unit(v):
    return v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-9)


UPPER = list(range(7, 17))
ARM = [12, 13, 15, 16]


def inject(J, ann, up, key, mag):
    """Returns (J', target truth-rep indices 0-based). Displacements are smoothed (9 frames) to avoid jumps."""
    n, nrep = len(J), len(ann) - 1
    w = np.zeros(n); u = np.full(n, -1.0); rep = np.full(n, -1)
    for r, (a, b) in enumerate(zip(ann, ann[1:])):
        t = np.arange(a, b + 1); uu = (t - a) / max(b - a, 1)
        u[t] = uu; w[t] = np.sin(np.pi * uu) ** 2; rep[t] = r
    if key in ('squat_shallow', 'pushup_shallow', 'row_standing_up', 'row_short_pull'):
        targets = list(range(3, nrep))
    elif key in ('squat_no_lockout', 'pushup_no_lockout'):
        targets = list(range(max(nrep - 2, 0), nrep))
    else:
        targets = list(range(nrep))
    on = np.isin(rep, targets) & (rep >= 0)
    J2 = J.copy()
    pel = J[:, 0]
    trunk = J[:, 8] - J[:, 0]
    k_up = unit(np.cross(trunk, up))  # +angle rotates the trunk towards up
    lr = unit(((J[:, 4] - J[:, 1]) + (J[:, 11] - J[:, 14])) / 2)
    lr = unit(lr - np.outer(lr @ up, up))
    start = {r: J[a] for r, a in enumerate(ann[:-1])}
    bottom = {r: J[(a + b) // 2] for r, (a, b) in enumerate(zip(ann, ann[1:]))}
    for t in np.where(on)[0]:
        r, ww = rep[t], w[t]
        if key == 'squat_knee_valgus':
            mid = (J[t, 3] + J[t, 6]) / 2
            for kn in (2, 5):
                s = (J[t, kn] - mid) @ lr[t]
                J2[t, kn] = J[t, kn] - mag * ww * s * lr[t]
        elif key in ('squat_shallow', 'pushup_shallow'):
            J2[t] = start[r] + (1 - mag * ww) * (J[t] - start[r])
        elif key in ('squat_no_lockout', 'pushup_no_lockout'):
            J2[t] = J[t] + mag * (1 - ww) * (bottom[r] - J[t])
        elif key == 'squat_hips_first':
            if u[t] >= 0.5:
                th = -np.radians(mag) * np.sin(np.pi * 2 * (u[t] - 0.5))
                J2[t, UPPER] = pel[t] + rodrigues(J[t, UPPER] - pel[t], np.broadcast_to(k_up[t], (10, 3)), np.full(10, th))
        elif key in ('pushup_hip_sag', 'pushup_hip_pike'):
            L = np.linalg.norm((J[t, 11] + J[t, 14]) / 2 - (J[t, 3] + J[t, 6]) / 2)
            d = (-1 if key == 'pushup_hip_sag' else 1) * mag * ww * L * up
            for j, f in ((0, 1), (1, 1), (4, 1), (7, .5), (2, .5), (5, .5)):
                J2[t, j] = J[t, j] + f * d
        elif key in ('pushup_head_drop', 'pushup_head_up', 'row_head_up'):
            h = J[t, 10] - J[t, 8]
            tgt = -up if key == 'pushup_head_drop' else up
            k = unit(np.cross(h, tgt))
            for j in (9, 10):
                J2[t, j] = J[t, 8] + rodrigues(J[t, j] - J[t, 8], k, np.array(np.radians(mag) * ww))
        elif key == 'row_torso_swing':
            J2[t, UPPER] = pel[t] + rodrigues(J[t, UPPER] - pel[t], np.broadcast_to(k_up[t], (10, 3)), np.full(10, np.radians(mag) * ww))
        elif key == 'row_standing_up':
            J2[t, UPPER] = pel[t] + rodrigues(J[t, UPPER] - pel[t], np.broadcast_to(k_up[t], (10, 3)), np.full(10, np.radians(mag)))
        elif key == 'row_short_pull':
            a = ann[r]
            for j, sh in ((12, 11), (13, 11), (15, 14), (16, 14)):
                tgt = J[t, sh] + (J[a, j] - J[a, sh])
                J2[t, j] = J[t, j] + mag * ww * (tgt - J[t, j])
        else:
            raise SystemExit(f'unknown fault {key}')
    D = J2 - J
    k9 = np.ones(9) / 9
    D = np.apply_along_axis(lambda x: np.convolve(np.pad(x, 4, mode='edge'), k9, mode='valid'), 0, D)
    return J + D, targets


def fault(raw, out, key, mag, idx_path):
    idx = json.load(open(idx_path))
    os.makedirs(f'{out}/2d', exist_ok=True); os.makedirs(f'{out}/3d', exist_ok=True)
    meta = {}
    for name, m in idx.items():
        J, cams, ann = load_clip(raw, m['subject'], m['exercise'])
        J2, targets = inject(J, ann, np.array(m['up']), key, float(mag))
        write_csvs(J2, cams[m['cam']], name, RAW_NAME[m['app_exercise']], f'{out}/2d', f'{out}/3d')
        meta[name] = targets
    json.dump(meta, open(f'{out}/targets.json', 'w'))


def _selftest():
    rng = np.random.default_rng(0)
    v = rng.normal(size=(5, 3)); k = unit(rng.normal(size=(5, 3)))
    r = rodrigues(v, k, np.full(5, 0.3))
    assert np.allclose(np.linalg.norm(r, axis=1), np.linalg.norm(v, axis=1))
    vv = np.array([1., 0, 0]); uu = np.array([0, 0, 1.])
    assert rodrigues(vv, unit(np.cross(vv, uu)), np.array(0.1))[2] > 0  # rotates towards up
    c = {'intrinsics_w_distortion': {'f': [[1000, 1000]], 'c': [[450, 450]], 'k': [[0, 0, 0]], 'p': [[0, 0]]}}
    assert np.allclose(project(np.array([[0.1, -0.2, 2.0]]), c), [[500, 350]])
    k, s = picks(101); assert s[-1] <= 100 and s[3] == 5
    print('selftest ok')


if __name__ == '__main__':
    cmd = sys.argv[1]
    if cmd == 'selftest': _selftest()
    elif cmd == 'prep': prep(sys.argv[2], sys.argv[3], sys.argv[4].split(',') if len(sys.argv) > 4 else None)
    elif cmd == 'fault': fault(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6])
