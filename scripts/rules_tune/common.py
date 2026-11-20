"""Shared loading and rule quantities for the rules-tune evaluation (prereg docs/results/rules_tune_20261120_prereg.md).

q(key, rep, history) mirrors FormWarningTracker.judge (3D metrics): the key fires when q > t. Reps without a 3D
judgement (warnings_3d null) have q = None (never fire, still in the denominator).
"""
import glob, json, math, os

EV = os.path.expanduser('~/bpt-runs/judge-eval-20261120')
RT = os.path.expanduser('~/bpt-runs/rules-tune-20261120')
TUNE_SUBJ = {'s03', 's05', 's08', 's10'}
TEST_SUBJ = {'s04', 's07', 's09', 's11'}
TUNE_SETS = {'squat_0000', 'squat_0002', 'pushup_0000', 'pushup_0002', 'barbellrow_0000', 'barbellrow_0002'}
MAIN = {'squat': 'squat', 'pushup': 'pushup', 'barbell_row': 'row'}       # Fit3D motion -> app exercise
VARIANT = {'diamond_pushup': 'pushup', 'barbell_dead_row': 'row'}
JSON_EX = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row'}

KEYS = {
    'squat': ['squat_hips_first', 'squat_knee_valgus', 'squat_shallow', 'squat_no_lockout', 'squat_lean_drift', 'squat_depth_fade'],
    'pushup': ['pushup_hip_sag', 'pushup_hip_pike', 'pushup_shallow', 'pushup_no_lockout', 'pushup_head_drop', 'pushup_head_up',
               'pushup_depth_fade'],
    'row': ['row_torso_swing', 'row_standing_up', 'row_short_pull', 'row_head_up'],
}
# key -> (FormStrictness field, q = sign * field-threshold mapping: threshold = SIGN * t)
FIELD = {
    'squat_hips_first': ('squat.hipsFirstTorsoRiseDegrees', 1), 'squat_shallow': ('squat.shallowOverBaselineDegrees', 1),
    'squat_no_lockout': ('squat.noLockoutBelowSetMaxDegrees', 1), 'squat_knee_valgus': ('squat.valgusKneeAnkleGapRatio', -1),
    'squat_lean_drift': ('squat.leanDriftDegrees', 1), 'squat_depth_fade': ('squat.depthFadeDegrees', 1),
    'pushup_hip_sag': ('pushUp.hipSagDeviation', 1), 'pushup_hip_pike': ('pushUp.hipPikeDeviation', 1),
    'pushup_shallow': ('pushUp.shallowOverBaselineDegrees', 1), 'pushup_no_lockout': ('pushUp.noLockoutBelowSetMaxDegrees', 1),
    'pushup_head_drop': ('pushUp.headDropDeviation', 1), 'pushup_head_up': ('pushUp.headUpDeviation', 1),
    'pushup_depth_fade': ('pushUp.depthFadeDegrees', 1),
    'row_torso_swing': ('row.torsoSwingRangeDegrees', 1), 'row_standing_up': ('row.standingUpDegrees', 1),
    'row_short_pull': ('row.shortPullBelowBaseline', 1), 'row_head_up': ('row.headUpDeviation', 1),
}
STANDARD = {  # app values (FormWarnings.swift), in q units
    'squat_hips_first': 8.0, 'squat_shallow': 15.0, 'squat_no_lockout': 10.0, 'squat_knee_valgus': -1.0,
    'squat_lean_drift': 8.0, 'squat_depth_fade': 10.0, 'pushup_hip_sag': 0.14, 'pushup_hip_pike': 0.08,
    'pushup_shallow': 15.0, 'pushup_no_lockout': 10.0, 'pushup_head_drop': 0.376, 'pushup_head_up': 0.15,
    'pushup_depth_fade': 15.0, 'row_torso_swing': 39.9, 'row_standing_up': 10.0, 'row_short_pull': 0.10, 'row_head_up': 0.15,
}
STEP = {k: (0.5 if 'Degrees' in f else 0.005) for k, (f, _) in FIELD.items()}
SIDE_KEYS = {ex: [k for k in ks if k != 'squat_knee_valgus'] for ex, ks in KEYS.items()}


def load(path):
    if not os.path.exists(path): return None
    j = json.load(open(path))
    reps = []
    for r in j['reps']:
        ev = r.get('delivery_decision_evidence') or {}
        a = ev.get('selected_delivery_assessed_keys')
        reps.append({'i': r['rep_index'], 'sf': r['start_frame'], 'ef': r['end_frame'], 't0': r.get('start_time'),
                     't1': r.get('end_time'), 'w': set(r['warnings']), 'w3': r.get('warnings_3d'),
                     'a': set(a) if a is not None else None, 'm': r.get('metrics_3d') or {}})
    return {'reps': reps, 'count': j['session']['rep_count'], 'ends': j['session'].get('rep_end_frames'),
            'events': j.get('events', [])}


def median(v):
    v = sorted(v)
    if not v: return None
    n = len(v)
    return v[n // 2] if n % 2 else (v[n // 2 - 1] + v[n // 2]) / 2


def wrap(d):
    r = math.remainder(d, 360)
    return 180.0 if r == -180 else r


def quantities(reps, lockout=True):
    """Per rep {key: q or None}, replaying judge's history (3D-judged reps only)."""
    hist, out = [], []
    kt, ht, et = ('lockout_knee_max', 'lockout_hip_angle_max', 'lockout_elbow_max') if lockout else ('knee_max', 'hip_angle_max', 'elbow_max')
    for r in reps:
        if r['w3'] is None:
            out.append({}); continue
        m = r['m']; q = {}

        def base(name):
            if len(hist) < 3 or name not in m: return None
            return median([h[name] for h in hist[:3] if name in h])

        def over_base(name):
            b = base(name)
            return None if b is None else m[name] - b

        def set_max(name):
            if name not in m: return None
            return max([h[name] for h in hist if name in h] + [m[name]]) - m[name]

        def trend(name):
            allm = hist + [m]
            if len(allm) < 6: return None
            f, l = [x.get(name) for x in allm[:3]], [x.get(name) for x in allm[-3:]]
            if None in f or None in l: return None
            return sum(l) / 3 - sum(f) / 3

        if all(k in m for k in ('hips_first_torso_rise', 'hips_first_hip_rise_speed', 'hips_first_shoulder_rise_speed')):
            q['squat_hips_first'] = m['hips_first_torso_rise'] if m['hips_first_hip_rise_speed'] > m['hips_first_shoulder_rise_speed'] else -math.inf
        q['squat_shallow'] = over_base('knee_min')
        a, b = set_max(kt), set_max(ht)
        q['squat_no_lockout'] = None if a is None and b is None else max(x for x in (a, b) if x is not None)
        q['squat_knee_valgus'] = -m['knee_ankle_gap_ratio_min'] if 'knee_ankle_gap_ratio_min' in m else None
        q['squat_lean_drift'] = trend('torso_at_bottom')
        q['squat_depth_fade'] = trend('knee_min')
        q['pushup_hip_sag'] = m.get('hip_dev_max')
        q['pushup_hip_pike'] = -m['hip_dev_min'] if 'hip_dev_min' in m else None
        q['pushup_shallow'] = over_base('elbow_min')
        q['pushup_no_lockout'] = set_max(et)
        q['pushup_head_drop'] = m.get('head_dev_change_max')
        q['pushup_head_up'] = -m['head_dev_change_min'] if 'head_dev_change_min' in m else None
        q['pushup_depth_fade'] = trend('elbow_min')
        q['row_torso_swing'] = m['torso_max'] - m['torso_min'] if 'torso_max' in m and 'torso_min' in m else None
        b = base('torso_mean')
        q['row_standing_up'] = None if b is None or 'torso_mean' not in m else wrap(b - m['torso_mean'])
        b = base('elbow_behind_max')
        q['row_short_pull'] = None if b is None or 'elbow_behind_max' not in m else b - m['elbow_behind_max']
        q['row_head_up'] = q['pushup_head_up']
        out.append(q)
        hist.append(m)
    return out


def fires(q, t):
    return q is not None and q > t


def fit3d_index():
    return json.load(open(f'{EV}/fit3d/index.json'))


def fit3d_runs(run_dir, names=None):
    """{clip: loaded} for main + variant motions (no deadlift)."""
    idx = fit3d_index(); out = {}
    for n, m in idx.items():
        if m['exercise'] == 'deadlift' or (names and n not in names): continue
        r = load(f'{run_dir}/{n}_{JSON_EX[m["app_exercise"]]}_mhalpe26.json')
        if r: out[n] = r
    return out


def ex3d_runs(run_dir, nested=True):
    """{(set, cam): loaded}. nested: run_dir/<set>/<cam>_<ex>_mhalpe26.json."""
    out = {}
    for f in glob.glob(f'{run_dir}/*/*_mhalpe26.json'):
        s = os.path.basename(os.path.dirname(f)); cam = os.path.basename(f).split('_')[0]
        r = load(f)
        if r: out[(s, cam)] = r
    return out


def ex_of_set(s):
    return 'squat' if s.startswith('squat') else 'pushup' if s.startswith('pushup') else 'row'


def kappa(tp, fp, fn, tn):
    n = tp + fp + fn + tn
    if not n: return None
    po = (tp + tn) / n
    pe = ((tp + fp) * (tp + fn) + (fn + tn) * (fp + tn)) / n / n
    return None if abs(1 - pe) < 1e-12 else (po - pe) / (1 - pe)


def wilson(k, n, z=1.96):
    if not n: return None
    p = k / n; d = 1 + z * z / n; c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return [round(max(0, c - h), 3), round(min(1, c + h), 3)]


def pearson(xs, ys):
    n = len(xs)
    if n < 3: return None
    mx, my = sum(xs) / n, sum(ys) / n
    sx = math.sqrt(sum((x - mx) ** 2 for x in xs)); sy = math.sqrt(sum((y - my) ** 2 for y in ys))
    if sx == 0 or sy == 0: return None
    return sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sx / sy


def overlap_match(a, b):
    """Pairs of reps (from two cameras of one set) overlapping >= 50 % of the shorter one, best overlap first-come."""
    pairs, used = [], set()
    for i, r in enumerate(a):
        best, bo = None, 0
        for j, s in enumerate(b):
            if j in used or r['t0'] is None or s['t0'] is None: continue
            ov = min(r['t1'], s['t1']) - max(r['t0'], s['t0'])
            short = min(r['t1'] - r['t0'], s['t1'] - s['t0'])
            if short > 0 and ov / short >= 0.5 and ov > bo: best, bo = j, ov
        if best is not None: used.add(best); pairs.append((i, best))
    return pairs
