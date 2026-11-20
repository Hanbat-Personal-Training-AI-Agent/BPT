"""C2 fault grid (prereg 실행 / 수정 1): inject.py inputs -> pose-replay G path (strict, every key view-free, mocap body).

  cfault.py RAW OUT      OUT/C2/base and OUT/C2/<key>/<mag>/{2d,3d,out}. Run under `lockf -k /tmp/bpt-heavy.lock`.
"""
import concurrent.futures as cf, json, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
W = os.path.abspath(os.path.join(HERE, '..', '..'))
B = f'{W}/ios/CalibrationEngineKit/.build/release/pose-replay'
EV = os.path.expanduser('~/bpt-runs/judge-eval-20261120')
MAGS = {
    'squat_heel_rise': [5, 10, 15, 20, 30], 'squat_stance_width': [0.1, 0.2, 0.3, 0.4, 0.5],
    'squat_torso_shin': [5, 10, 20, 30], 'squat_above_parallel': [0.1, 0.2, 0.3, 0.4, 0.5],
    'pushup_elbow_flare': [10, 20, 30, 45], 'pushup_hand_width': [0.1, 0.2, 0.3, 0.4, 0.5],
    'pushup_hand_under_shoulder': [5, 10, 15, 20],
    'row_leg_drive': [0.2, 0.4, 0.6, 0.8], 'row_shrug': [0.02, 0.04, 0.06, 0.08, 0.12], 'row_setup_upright': [5, 10, 15, 20, 30],
    'row_grip_width': [0.1, 0.2, 0.3, 0.4, 0.5], 'row_stance_width': [0.1, 0.2, 0.3, 0.4, 0.5], 'row_bar_path': [5, 10, 15, 20],
}
EXARG = {'squat': 'squat', 'pushup': 'pushup', 'barbell_row': 'row'}


def replay(d, ex, names, out):
    vids = [f'{EV}/fit3d/video30/{n}.mp4' for n in names]
    os.makedirs(f'{d}/out', exist_ok=True)
    with open(f'{d}/out.log', 'a') as f:
        subprocess.run([B, '--exercise', EXARG[ex], '--model', 'mhalpe26', '--keypoints-dir', f'{d}/2d', '--gt3d-dir', f'{d}/3d',
                        '--strictness', 'strict', '--view-free-keys', 'all', '--bone-targets', f'{out}/body_gt.json', '--output-dir',
                        f'{d}/out', *vids], stdout=f, stderr=subprocess.STDOUT, check=False)


def main(raw, out):
    idx = json.load(open(f'{EV}/fit3d/index_faults.json'))
    names = {ex: sorted(n for n, m in idx.items() if m['exercise'] == ex) for ex in EXARG}
    py = sys.executable
    jobs = [('base', 0, None)] + [(k, m, None) for k, ms in MAGS.items() for m in ms]

    def go(j):
        key, mag, _ = j
        d = f'{out}/C2/base' if key == 'base' else f'{out}/C2/{key}/{mag}'
        if not os.path.exists(f'{d}/targets.json'):
            subprocess.run([py, '-I', f'{HERE}/inject.py', raw, d, key, str(mag)], check=True)
        exs = list(EXARG) if key == 'base' else [next(e for e in EXARG if e == __import__('inject').KEY_EX[key])]
        if os.path.isdir(f'{d}/out') and any(f.endswith('.json') for f in os.listdir(f'{d}/out')): return  # done
        for ex in exs:
            replay(d, ex, names[ex], out)
        print('C2', d, flush=True)
    sys.path.insert(0, HERE)
    with cf.ThreadPoolExecutor(3) as ex: list(ex.map(go, jobs))


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
