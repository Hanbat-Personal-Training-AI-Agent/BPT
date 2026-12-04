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


PT_T = {'stance_lo_cm': -5.0, 'stance_hi_ratio': 1.5, 'parallel_cm': 0.0, 'torso_shin': 10.0, 'width_lo': 1.0, 'width_hi': 1.5,
        'hand_cm': 10.0, 'upright': 30.0, 'slack_cm': 5.0, 'midfoot_cm': 10.0}  # FormWarnings.swift expansion defaults


def pt_fire(key, m):
    """Gate-free mirror of the Swift expansion PT rules on one rep's 3D metrics (None = metric missing)."""
    sw, hw, T = m.get('shoulder_width_cm'), m.get('hip_width_cm'), PT_T
    def out(v, lo, hi): return None if v is None or lo is None or hi is None else (v < lo or v > hi)
    g = lambda k: m.get(k)
    if key == 'squat_stance_width': return out(g('stance_cm'), sw and sw + T['stance_lo_cm'], sw and sw * T['stance_hi_ratio'])
    if key == 'squat_above_parallel': return None if g('depth_cm') is None else g('depth_cm') > T['parallel_cm']
    if key == 'squat_torso_shin': return None if g('torso_shin') is None else g('torso_shin') > T['torso_shin']
    if key in ('pushup_hand_width', 'row_grip_width', 'deadlift_grip_width'):
        return out(g('grip_cm'), sw and sw * T['width_lo'], sw and sw * T['width_hi'])
    if key == 'pushup_hand_under_shoulder': return None if g('hand_offset_cm') is None else abs(g('hand_offset_cm')) > T['hand_cm']
    if key == 'row_setup_upright': return None if g('torso_mean') is None else 90 - g('torso_mean') > T['upright']
    if key in ('row_bar_path', 'deadlift_bar_path'):
        return None if g('bar_midfoot_cm') is None else abs(g('bar_midfoot_cm')) > T['midfoot_cm']
    if key in ('row_stance_width', 'deadlift_stance_width'):
        return out(g('stance_cm'), hw and hw - T['slack_cm'], sw and sw + T['slack_cm'])
    raise KeyError(key)


def fires_pt(r, key):
    return None if r['w3'] is None else pt_fire(key, r['m'])


def fit3d_all(run_dir, deadlift=True):
    idx = fit3d_index(); out = {}
    for n, m in idx.items():
        if m['exercise'] == 'deadlift' and not deadlift: continue
        r = load(f'{run_dir}/{n}_{JSON_EX[m["app_exercise"]]}_mhalpe26.json')
        if r: out[n] = r
    return out
