"""pose-replay runs for the rules-tune candidate (prereg docs/results/rules_tune_20261120_prereg.md).

  run.py OUT TAG [extra pose-replay args...]
TAG M/T = app path (P_on 2D CSV -> XS), HM/HT = same 2D + Fit3D mocap 3D (Fit3D only). Fit3D: squat, pushup,
diamond_pushup, barbell_row, barbell_dead_row (no deadlift). Ex3D: every set. Run under `lockf -k /tmp/bpt-heavy.lock`.
"""
import concurrent.futures as cf, json, os, subprocess, sys

W = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
B = f'{W}/ios/CalibrationEngineKit/.build/release/pose-replay'
XS = f'{W}/ios/Runner/NativePose/Models/motionagformer_xs.mlpackage'
EV = os.path.expanduser('~/bpt-runs/judge-eval-20261120')
EXARG = {'squat': 'squat', 'pushup': 'pushup', 'row': 'row'}


def replay(args, out):
    os.makedirs(out, exist_ok=True)
    with open(out + '.log', 'a') as f:
        subprocess.run([B, *args, '--output-dir', out], stdout=f, stderr=subprocess.STDOUT, check=False)


def main(out, tag, extra):
    mocap = tag.startswith('H')
    lift = ['--gt3d-dir', f'{EV}/fit3d/G3d'] if mocap else ['--motion3d', XS]
    idx = json.load(open(f'{EV}/fit3d/index.json'))
    jobs = []
    for app in ('squat', 'pushup', 'row'):
        vids = sorted(f'{EV}/fit3d/video30/{n}.mp4' for n, m in idx.items() if m['app_exercise'] == app)
        jobs.append((['--exercise', EXARG[app], '--model', 'mhalpe26', '--keypoints-dir', f'{EV}/fit3d/P_on'] + lift + extra + vids,
                     f'{out}/fit3d/{tag}'))
    if not mocap:
        src = f'{EV}/ex3d/P_video'
        for s in sorted(os.listdir(src)):
            if not os.path.isdir(f'{src}/{s}'): continue
            ex = 'squat' if s.startswith('squat') else 'pushup' if s.startswith('pushup') else 'row'
            jobs.append((['--exercise', ex, '--model', 'mhalpe26', '--keypoints-dir', f'{src}/{s}', '--motion3d', XS] + extra
                         + [f'{src}/{s}/{c}.mp4' for c in ('cam1', 'cam2', 'cam3')], f'{out}/ex3d/{tag}/{s}'))
    with cf.ThreadPoolExecutor(3) as ex:
        list(ex.map(lambda j: replay(*j), jobs))


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2], sys.argv[3:])
