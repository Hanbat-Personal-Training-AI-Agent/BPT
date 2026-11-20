"""pose-replay runs for the fault expansion (prereg docs/results/fault_expansion_20261120_prereg.md).

  run.py OUT TAG [--body] [--ex3d] [--only-fit3d] [extra pose-replay args...]
TAG starting with H = same 2D + Fit3D mocap 3D (judge-eval G3d). --body = per-subject mocap body (OUT/body_gt.json), --body-smplx = SMPL-X via the app path (OUT/body_smplx.json), as the
personal body / bone targets. Fit3D: squat, pushup, diamond_pushup, barbell_row, barbell_dead_row, deadlift. Ex3D (--ex3d): every set.
Run under `lockf -k /tmp/bpt-heavy.lock`.
"""
import concurrent.futures as cf, json, os, subprocess, sys

W = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
B = f'{W}/ios/CalibrationEngineKit/.build/release/pose-replay'
XS = f'{W}/ios/Runner/NativePose/Models/motionagformer_xs.mlpackage'
EV = os.path.expanduser('~/bpt-runs/judge-eval-20261120')
EXARG = {'squat': 'squat', 'pushup': 'pushup', 'row': 'row', 'deadlift': 'deadlift'}


def replay(args, out):
    os.makedirs(out, exist_ok=True)
    with open(out + '.log', 'a') as f:
        subprocess.run([B, *args, '--output-dir', out], stdout=f, stderr=subprocess.STDOUT, check=False)


def main(out, tag, flags, extra):
    mocap = tag.startswith('H')
    lift = ['--gt3d-dir', f'{EV}/fit3d/G3d'] if mocap else ['--motion3d', XS]
    body = ['--bone-targets', f'{out}/body_gt.json'] if '--body' in flags else []
    if '--body-smplx' in flags: body = ['--bone-targets', f'{out}/body_smplx.json']
    idx = json.load(open(f'{EV}/fit3d/index.json'))
    jobs = []
    if '--ex3d-only' not in flags:
        for app in EXARG:
            vids = sorted(f'{EV}/fit3d/video30/{n}.mp4' for n, m in idx.items() if m['app_exercise'] == app)
            jobs.append((['--exercise', EXARG[app], '--model', 'mhalpe26', '--keypoints-dir', f'{EV}/fit3d/P_on'] + lift + body + extra
                         + vids, f'{out}/fit3d/{tag}'))
    if '--ex3d' in flags or '--ex3d-only' in flags:
        src = f'{EV}/ex3d/P_video'
        for s in sorted(os.listdir(src)):
            if not os.path.isdir(f'{src}/{s}'): continue
            ex = 'squat' if s.startswith('squat') else 'pushup' if s.startswith('pushup') else 'row'
            jobs.append((['--exercise', ex, '--model', 'mhalpe26', '--keypoints-dir', f'{src}/{s}', '--motion3d', XS] + extra
                         + [f'{src}/{s}/{c}.mp4' for c in ('cam1', 'cam2', 'cam3')], f'{out}/ex3d/{tag}/{s}'))
    with cf.ThreadPoolExecutor(3) as ex:
        list(ex.map(lambda j: replay(*j), jobs))


if __name__ == '__main__':
    a = sys.argv[3:]
    main(sys.argv[1], sys.argv[2], [x for x in a if x in ('--body', '--body-smplx', '--ex3d', '--ex3d-only')],
         [x for x in a if x not in ('--body', '--body-smplx', '--ex3d', '--ex3d-only')])
