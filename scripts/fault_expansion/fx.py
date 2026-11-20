"""Shared quantities for the fault expansion (prereg docs/results/fault_expansion_20261120_prereg.md + 수정 1)."""
import json, math, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'rules_tune'))
from common import *  # noqa: F401,F403  load, quantities, choose helpers, splits, kappa, wilson, pearson, overlap_match
from tune import choose, rate, gate_pass  # noqa: E402

FX = os.path.expanduser('~/bpt-runs/fault-expansion-20261120')
TUNED = {  # key -> (exercise, metric, FormStrictness field, step)
    'squat_heel_rise': ('squat', 'heel_rise_max', 'squat.heelRiseShinRatio', 0.005),
    'pushup_elbow_flare': ('pushup', 'elbow_flare_bottom', 'pushUp.elbowFlareDegrees', 0.5),
    'row_leg_drive': ('row', 'knee_ext_pull', 'row.legDriveDegrees', 0.5),
    'row_shrug': ('row', 'shoulder_elev_rise', 'row.shrugElevationRise', 0.005),
}
RETUNE = {'row_torso_swing': 'row.torsoSwingRangeDegrees', 'row_standing_up': 'row.standingUpDegrees',
          'row_short_pull': 'row.shortPullBelowBaseline'}
OLD_STRICT = {'row_torso_swing': 7.0, 'row_standing_up': 10.0, 'row_short_pull': 0.10}
# PT keys (fixed strict targets; fire = key in the strict run's 3D warnings). value = continuous metric for r / accuracy.
PT = {
    'squat_stance_width': ('squat', True, 'stance_cm'), 'squat_above_parallel': ('squat', False, 'depth_cm'),
    'squat_torso_shin': ('squat', False, 'torso_shin'),
    'pushup_hand_width': ('pushup', True, 'grip_cm'), 'pushup_hand_under_shoulder': ('pushup', True, 'hand_offset_cm'),
    'row_setup_upright': ('row', False, 'torso_mean'), 'row_bar_path': ('row', False, 'bar_midfoot_cm'),
    'row_grip_width': ('row', True, 'grip_cm'), 'row_stance_width': ('row', True, 'stance_cm'),
    'deadlift_stance_width': ('deadlift', True, 'stance_cm'), 'deadlift_grip_width': ('deadlift', True, 'grip_cm'),
    'deadlift_bar_path': ('deadlift', False, 'bar_midfoot_cm'),
}
CM_METRICS = ['stance_cm', 'grip_cm', 'hand_offset_cm', 'bar_midfoot_cm', 'depth_cm', 'rom_cm', 'shoulder_width_cm', 'hip_width_cm',
              'torso_shin']
JSON_EX['deadlift'] = 'deadlift'


def qmap(reps, ex):
    """Per rep {key: q or None} for the tuned and re-tuned keys (q > t fires); PT keys are read from w3 elsewhere."""
    base = quantities(reps, lockout=False)
    out = []
    for r, q in zip(reps, base):
        d = {}
        if r['w3'] is not None:
            for k, (e, metric, _, _) in TUNED.items():
                if e == ex: d[k] = r['m'].get(metric)
            if ex == 'row':
                for k in RETUNE: d[k] = q.get(k)
        out.append(d)
    return out


def fires_pt(r, key):
    return None if r['w3'] is None else key in r['w3']


def fit3d_all(run_dir, deadlift=True):
    idx = fit3d_index(); out = {}
    for n, m in idx.items():
        if m['exercise'] == 'deadlift' and not deadlift: continue
        r = load(f'{run_dir}/{n}_{JSON_EX[m["app_exercise"]]}_mhalpe26.json')
        if r: out[n] = r
    return out
