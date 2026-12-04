"""Test-split report for the fault expansion (prereg 시험 세트 보고 + 수정 1·2).

  eval_fx.py TUNE.json OUT.json
Reads judge-eval P_standard / P_strict (Fit3D + Ex3D), FX fit3d/S (new strict, app gates, SMPL-X body) and ex3d/S, gate-free
fit3d/{X,XS,XB,HX} and ex3d/X, and the C2 / judge-eval C fault grids.
"""
import json, math, sys
from fx import *  # noqa: F403
from tune_fx import (rates, fire_fn, kappa_same, injection, same_reps, first_rep_only, ex_of_key, runs)  # noqa: E402

STD_DELIVERED = {  # keys standard sends (FormCommonConfig default) per exercise, posture keys only
    'squat': ['squat_hips_first', 'squat_shallow', 'squat_lean_drift', 'squat_depth_fade'],
    'pushup': ['pushup_hip_sag', 'pushup_head_drop', 'pushup_hand_position', 'pushup_depth_fade'],
    'row': ['row_torso_swing', 'row_standing_up', 'row_short_pull', 'row_head_up'],
}
EXN = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row'}


def per_key(fit, ex3, keys, ex):
    """{key: det, fa} with fire = key in the rep's delivered warnings (w). Reps of the exercise's test split."""
    out = {}
    for k in keys:
        if first_rep_only(k):
            f = lambda R: [0 if not R['reps'] else int(k in R['reps'][0]['w'])]
        else:
            f = lambda R: [int(k in r['w']) for r in R['reps']]
        a = [x for R in fit.values() for x in f(R)]; b = [x for R in ex3.values() for x in f(R)]
        out[k] = {'det': [sum(b), len(b)], 'fa': [sum(a), len(a)], 'fa_ci': wilson(sum(a), len(a))}
    return out


def any_rate(runs_, keys):
    reps = [r for R in runs_.values() for r in R['reps']]
    return [sum(any(k in r['w'] for k in keys) for r in reps), len(reps)]


def main(tune_path, out):
    T = json.load(open(tune_path)); K = T['keys']
    idx = fit3d_index()
    test_f = lambda runs_, ex: {n: R for n, R in runs_.items() if idx[n]['subject'] in TEST_SUBJ and idx[n]['exercise'] == EXN[ex]}
    test_e = lambda runs_, ex: {k: R for k, R in runs_.items() if k[0] not in TUNE_SETS and ex_of_set(k[0]) == ex}
    P = {m: (fit3d_all(f'{EV}/fit3d/P_{m}'), ex3d_runs(f'{EV}/ex3d/P_{m}')) for m in ('standard', 'strict')}
    S = (fit3d_all(f'{FX}/fit3d/S'), ex3d_runs(f'{FX}/ex3d/S'))
    new_keys = [k for k in list(TUNED) + list(PT) if K.get(k, {}).get('deliver') and ex_of_key(k) != 'deadlift']
    res = {'exercises': {}}
    for ex in ('squat', 'pushup', 'row'):
        new = [k for k in new_keys if ex_of_key(k) == ex]
        modes = {'standard': (P['standard'], STD_DELIVERED[ex]), 'strict_old': (P['strict'], STD_DELIVERED[ex]),
                 'strict_new': (S, STD_DELIVERED[ex] + new)}
        e = {'delivered_types': {m: len(v[1]) for m, v in modes.items()}, 'new_delivered': new}
        allk = STD_DELIVERED[ex] + new
        for m, ((F, E), keys) in modes.items():
            f, x = test_f(F, ex), test_e(E, ex)
            e[m] = {'keys': per_key(f, x, allk, ex), 'any_det': any_rate(x, keys), 'any_fa': any_rate(f, keys),
                    'clips': [len(f), len(x)]}
        res['exercises'][ex] = e
    # gate-free (test split): X for tuned/re-tuned keys, XS (SMPL-X body) / XB / X for PT keys
    X, XS, XB, HX = runs('X'), runs('XS'), runs('XB'), runs('HX'); EX = ex3d_runs(f'{FX}/ex3d/X')
    gf = {}
    for key, row in K.items():
        if row.get('t') is None and key not in PT: continue
        ex = ex_of_key(key); f = fire_fn(key, row.get('t'))
        g = {}
        for tag, R in (('X', X), ('XS', XS), ('XB', XB)):
            sub = {n: R[n] for n in R if idx[n]['subject'] in TEST_SUBJ and idx[n]['exercise'] == {**EXN, 'deadlift': 'deadlift'}[ex]}
            g[f'fa_{tag}'] = list(rates(sub, key, f, {n: qmap(v['reps'], ex) for n, v in sub.items()}))
        te = {k: EX[k] for k in EX if k[0] not in TUNE_SETS and ex_of_set(k[0]) == ex}
        g['det_X'] = list(rates(te, key, f, {k: qmap(v['reps'], ex) for k, v in te.items()}))
        cams = {}
        for k, v in te.items():
            fi, tot, _ = rates({k: v}, key, f, {k: qmap(v['reps'], ex)})
            c = cams.setdefault(k[1], [0, 0]); c[0] += fi; c[1] += tot
        g['det_by_cam'] = cams
        ref = XS if key in PT else X
        names = [n for n in ref if idx[n]['subject'] in TEST_SUBJ and idx[n]['exercise'] == {**EXN, 'deadlift': 'deadlift'}[ex]]
        g['mocap_test'] = kappa_same(ref, HX, names, key, f, {n: qmap(ref[n]['reps'], ex) for n in names},
                                     {n: qmap(HX[n]['reps'], ex) for n in HX})
        if ex != 'deadlift':
            g['injection_test'], g['injection_test_monotonic'] = injection(key, row.get('t'), TEST_SUBJ)
        g['fa_X_pct'] = round(100 * g['fa_X'][0] / max(g['fa_X'][1], 1), 1)
        gf[key] = g
    res['gate_free_test'] = gf
    # metric accuracy (cm): every Fit3D clip, same reps vs HX
    acc = {}
    for tag, R in (('XS', XS), ('XB', XB), ('X', X)):
        errs = {m: [] for m in CM_METRICS}
        for n in R:
            if n not in HX: continue
            for i, j in same_reps(R[n], HX[n]):
                a, b = R[n]['reps'][i]['m'], HX[n]['reps'][j]['m']
                for m in CM_METRICS:
                    if m in a and m in b and math.isfinite(a[m]) and math.isfinite(b[m]): errs[m].append(abs(a[m] - b[m]))
        acc[tag] = {m: {'mae': round(sum(v) / len(v), 2), 'median': round(median(v), 2), 'n': len(v)} for m, v in errs.items() if v}
    res['metric_accuracy'] = acc
    # rep counting
    same = tot = 0
    for n, R in S[0].items():
        Pn = P['standard'][0].get(n)
        if Pn: tot += 1; same += R['ends'] == Pn['ends']
    for k, R in S[1].items():
        Pn = P['standard'][1].get(k)
        if Pn: tot += 1; same += R['ends'] == Pn['ends']
    res['rep_ends_same'] = [same, tot]
    json.dump(res, open(out, 'w'), indent=1)
    print(json.dumps({ex: {m: (v[m]['any_det'], v[m]['any_fa']) for m in ('standard', 'strict_old', 'strict_new')}
                      for ex, v in res['exercises'].items()}, indent=0))


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
