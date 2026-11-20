"""pose-replay runs for the judgement-accuracy evaluation (prereg: docs/results/judge_accuracy_20261120_prereg.md).

  run_fit3d.py ROOT runs                 P (video) + P/H/G gate and strictness variants for every clip in ROOT/index.json
  run_fit3d.py ROOT faults RAW           section C fault grid (G path, one camera per clip)
  run_fit3d.py ROOT ex3d EX3D_P_DIR      Ex3D strict/relaxed replays from the standard run's 2D CSVs
Run under `lockf -k /tmp/bpt-heavy.lock`.
"""
import concurrent.futures as cf, json, os, subprocess, sys

W = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
B = f'{W}/ios/CalibrationEngineKit/.build/release/pose-replay'
XS = f'{W}/ios/Runner/NativePose/Models/motionagformer_xs.mlpackage'
EXARG = {'squat': 'squat', 'pushup': 'pushup', 'row': 'row', 'deadlift': 'deadlift'}
GATE = {'on': [], 'side': ['--front-view-ratio', '99', '--side-cutoff', '99'], 'front': ['--front-view-ratio', '0']}
FAULTS = {  # key -> (exercise, gate, magnitudes)
    'squat_knee_valgus': ('squat', 'front', [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]),
    'squat_shallow': ('squat', 'side', [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]),
    'squat_hips_first': ('squat', 'side', [5, 10, 15, 20, 30]),
    'squat_no_lockout': ('squat', 'side', [0.1, 0.2, 0.3, 0.4, 0.5]),
    'pushup_hip_sag': ('pushup', 'side', [0.02, 0.04, 0.06, 0.08, 0.12, 0.16]),
    'pushup_hip_pike': ('pushup', 'side', [0.02, 0.04, 0.06, 0.08, 0.12, 0.16]),
    'pushup_shallow': ('pushup', 'side', [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]),
    'pushup_no_lockout': ('pushup', 'side', [0.1, 0.2, 0.3, 0.4, 0.5]),
    'pushup_head_drop': ('pushup', 'side', [10, 20, 30, 45]),
    'pushup_head_up': ('pushup', 'side', [10, 20, 30, 45]),
    'row_torso_swing': ('barbell_row', 'side', [5, 10, 15, 20, 30, 40, 50]),
    'row_standing_up': ('barbell_row', 'side', [5, 10, 15, 20, 30]),
    'row_short_pull': ('barbell_row', 'side', [0.2, 0.4, 0.6, 0.8]),
    'row_head_up': ('barbell_row', 'side', [10, 20, 30, 45]),
}


def replay(args, out, log):
    os.makedirs(out, exist_ok=True)
    with open(log, 'a') as f:
        subprocess.run([B, *args, '--output-dir', out], stdout=f, stderr=subprocess.STDOUT, check=False)


def by_exercise(idx, names=None):
    g = {}
    for n, m in idx.items():
        if names is None or n in names: g.setdefault(m['app_exercise'], []).append(n)
    return g


def runs(root):
    idx = json.load(open(f'{root}/index.json'))
    # P from video, 3 at a time
    def p(n):
        m = idx[n]
        if os.path.exists(f'{root}/P_on/{n}_{json_ex(m)}_mhalpe26.json'): return
        replay(['--exercise', EXARG[m['app_exercise']], '--model', 'mhalpe26', '--motion3d', XS, f'{root}/video30/{n}.mp4'],
               f'{root}/P_on', f'{root}/P_on.log')
        print('P', n, flush=True)
    with cf.ThreadPoolExecutor(3) as ex: list(ex.map(p, sorted(idx)))
    jobs = []
    for app, names in by_exercise(idx).items():
        vids = [f'{root}/video30/{n}.mp4' for n in names]
        base = ['--exercise', EXARG[app], '--model', 'mhalpe26']
        for gate in ('side', 'front'):
            jobs.append((base + ['--keypoints-dir', f'{root}/P_on', '--motion3d', XS] + GATE[gate] + vids, f'P_{gate}'))
        for mode in ('strict', 'standard', 'relaxed'):
            jobs.append((base + ['--keypoints-dir', f'{root}/P_on', '--motion3d', XS, '--strictness', mode] + vids, f'P_{mode}'))
        for gate in ('on', 'side', 'front'):
            jobs.append((base + ['--keypoints-dir', f'{root}/P_on', '--gt3d-dir', f'{root}/G3d'] + GATE[gate] + vids, f'H_{gate}'))
            jobs.append((base + ['--keypoints-dir', f'{root}/G2d', '--gt3d-dir', f'{root}/G3d'] + GATE[gate] + vids, f'G_{gate}'))
        for mode in ('strict', 'relaxed'):
            jobs.append((base + ['--keypoints-dir', f'{root}/G2d', '--gt3d-dir', f'{root}/G3d', '--strictness', mode] + vids, f'G_{mode}'))
    with cf.ThreadPoolExecutor(3) as ex:
        list(ex.map(lambda j: replay(j[0], f'{root}/{j[1]}', f'{root}/{j[1]}.log'), jobs))


def json_ex(m):
    return {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row', 'deadlift': 'deadlift'}[m['app_exercise']]


def faults(root, raw):
    idx = json.load(open(f'{root}/index.json'))
    # one camera per clip: smallest view angle
    best = {}
    for n, m in idx.items():
        k = (m['subject'], m['exercise'])
        if k not in best or m['view_deg'] < idx[best[k]]['view_deg']: best[k] = n
    sub = {n: idx[n] for n in best.values()}
    json.dump(sub, open(f'{root}/index_faults.json', 'w'), indent=1)
    here = os.path.dirname(os.path.abspath(__file__))
    py = sys.executable
    jobs = []
    for key, (ex, gate, mags) in FAULTS.items():
        names = [n for n, m in sub.items() if m['exercise'] == ex]
        sub_ex = {n: sub[n] for n in names}
        p = f'{root}/C/{key}'; os.makedirs(p, exist_ok=True)
        json.dump(sub_ex, open(f'{p}/index.json', 'w'))
        base = ['--exercise', EXARG[sub_ex[names[0]]['app_exercise']], '--model', 'mhalpe26'] + GATE[gate]
        vids = [f'{root}/video30/{n}.mp4' for n in names]
        jobs.append((None, base + ['--keypoints-dir', f'{root}/G2d', '--gt3d-dir', f'{root}/G3d'] + vids, f'{p}/base'))
        for mag in mags:
            d = f'{p}/{mag}'
            jobs.append(([py, '-I', f'{here}/fit3d_gt.py', 'fault', raw, d, key, str(mag), f'{p}/index.json'],
                         base + ['--keypoints-dir', f'{d}/2d', '--gt3d-dir', f'{d}/3d'] + vids, f'{d}/out'))

    def go(j):
        if j[0]: subprocess.run(j[0], check=True)
        replay(j[1], j[2], j[2] + '.log')
        print('C', j[2], flush=True)
    with cf.ThreadPoolExecutor(3) as ex: list(ex.map(go, jobs))


def ex3d(root, pdir):
    seqs = sorted(os.listdir(pdir))
    jobs = []
    for s in seqs:
        ex = 'squat' if s.startswith('squat') else 'pushup' if s.startswith('pushup') else 'row'
        vids = [f'{pdir}/{s}/{c}.mp4' for c in ('cam1', 'cam2', 'cam3')]
        for mode in ('strict', 'standard', 'relaxed'):
            jobs.append((['--exercise', ex, '--model', 'mhalpe26', '--keypoints-dir', f'{pdir}/{s}', '--motion3d', XS,
                          '--strictness', mode] + vids, f'{root}/P_{mode}/{s}'))
    with cf.ThreadPoolExecutor(3) as ex: list(ex.map(lambda j: replay(j[0], j[1], j[1] + '.log'), jobs))


if __name__ == '__main__':
    cmd = sys.argv[2]
    if cmd == 'runs': runs(sys.argv[1])
    elif cmd == 'faults': faults(sys.argv[1], sys.argv[3])
    elif cmd == 'ex3d': ex3d(sys.argv[1], sys.argv[3])
