"""Held-out evaluation (prereg "시험 세트 보고"): standard / strict (judge-eval runs) vs tuned (rules-tune T run).

  evaluate.py TUNE.json OUT.json
"""
import json, sys
from collections import defaultdict
from common import *

QUIET = {'squat_no_lockout', 'squat_knee_valgus', 'pushup_no_lockout', 'pushup_hip_pike', 'pushup_shallow', 'pushup_head_up'}
NON_POSTURE = {'setup_side_view', 'praise_fixed', 'praise_good', 'setup_full_body', 'tracking_lost', 'row_shrug', 'squat_heel_rise'}


def main(tune_path, out):
    tune = json.load(open(tune_path))
    extra = {k for k in QUIET if k not in tune['withheld']}
    delivered = {
        'standard': lambda k: k not in QUIET and k not in NON_POSTURE,
        'strict': lambda k: k not in QUIET and k not in NON_POSTURE,
        'tuned': lambda k: k not in NON_POSTURE and k not in tune['withheld'] and (k not in QUIET or k in extra),
    }
    idx = fit3d_index()
    test_f = {n for n, m in idx.items() if m['subject'] in TEST_SUBJ and m['exercise'] != 'deadlift'}
    F = {'standard': fit3d_runs(f'{EV}/fit3d/P_standard', test_f), 'strict': fit3d_runs(f'{EV}/fit3d/P_strict', test_f),
         'tuned': fit3d_runs(f'{RT}/fit3d/T', test_f)}
    E = {'standard': ex3d_runs(f'{EV}/ex3d/P_standard'), 'strict': ex3d_runs(f'{EV}/ex3d/P_strict'), 'tuned': ex3d_runs(f'{RT}/ex3d/T')}
    E = {m: {k: v for k, v in r.items() if k[0] not in TUNE_SETS} for m, r in E.items()}
    res = {'fit3d_test_clips': {m: len(v) for m, v in F.items()}, 'ex3d_test_clips': {m: len(v) for m, v in E.items()}}

    def freps(mode, motions):
        return [(n, r) for n, v in F[mode].items() if idx[n]['exercise'] in motions for r in v['reps']]

    def ereps(mode, ex):
        return [(k, r) for k, v in E[mode].items() if ex_of_set(k[0]) == ex for r in v['reps']]

    per = {}
    for ex, keys in KEYS.items():
        main_m = [m for m, a in MAIN.items() if a == ex]; var_m = [m for m, a in VARIANT.items() if a == ex]
        for mode in ('standard', 'strict', 'tuned'):
            fr, er, vr = freps(mode, main_m), ereps(mode, ex), freps(mode, var_m)
            for key in keys + (['pushup_hand_position'] if ex == 'pushup' else []):
                fa = sum(key in r['w'] for _, r in fr); de = sum(key in r['w'] for _, r in er); va = sum(key in r['w'] for _, r in vr)
                ass_f = sum(r['a'] is not None and key in r['a'] for _, r in fr); ass_e = sum(r['a'] is not None and key in r['a'] for _, r in er)
                per[f'{ex}/{key}/{mode}'] = {
                    'delivered': delivered[mode](key), 'fa': fa, 'fa_n': len(fr), 'fa_rate': round(fa / len(fr), 3) if fr else None,
                    'fa_ci': wilson(fa, len(fr)), 'det': de, 'det_n': len(er), 'det_rate': round(de / len(er), 3) if er else None,
                    'det_ci': wilson(de, len(er)), 'assessed_fit3d': ass_f, 'assessed_ex3d': ass_e,
                    'variant_fa': va, 'variant_n': len(vr), 'variant_rate': round(va / len(vr), 3) if vr else None}
                if mode == 'tuned':
                    cams = defaultdict(lambda: [0, 0])
                    for (s, c), r in er: cams[c][0] += key in r['w']; cams[c][1] += 1
                    per[f'{ex}/{key}/{mode}']['det_by_cam'] = {c: f'{a}/{b}' for c, (a, b) in sorted(cams.items())}
            # any delivered warning: rep level and clip level
            def anyw(reps): return sum(any(delivered[mode](w) for w in r['w']) for _, r in reps)
            fclips = defaultdict(bool); eclips = defaultdict(bool)
            for n, r in fr: fclips[n] |= any(delivered[mode](w) for w in r['w'])
            for k, r in er: eclips[k] |= any(delivered[mode](w) for w in r['w'])
            per[f'{ex}/_any/{mode}'] = {'fa': anyw(fr), 'fa_n': len(fr), 'fa_rate': round(anyw(fr) / len(fr), 3) if fr else None,
                                        'fa_ci': wilson(anyw(fr), len(fr)),
                                        'det': anyw(er), 'det_n': len(er), 'det_rate': round(anyw(er) / len(er), 3) if er else None,
                                        'det_ci': wilson(anyw(er), len(er)),
                                        'clip_fa': f'{sum(fclips.values())}/{len(fclips)}', 'clip_det': f'{sum(eclips.values())}/{len(eclips)}',
                                        'variant_fa': anyw(vr), 'variant_n': len(vr)}
    res['per_rule'] = per
    # rep counting unchanged: tuned vs judge-eval P_standard rep end frames
    same = tot = 0; diff = []
    for n, v in F['tuned'].items():
        tot += 1; ok = v['ends'] == F['standard'][n]['ends']; same += ok
        if not ok: diff.append(n)
    for k, v in E['tuned'].items():
        tot += 1; ok = v['ends'] == E['standard'][k]['ends']; same += ok
        if not ok: diff.append('/'.join(k))
    allT = fit3d_runs(f'{RT}/fit3d/T'); allS = fit3d_runs(f'{EV}/fit3d/P_standard', set(allT))
    eT = ex3d_runs(f'{RT}/ex3d/T'); eS = ex3d_runs(f'{EV}/ex3d/P_standard')
    same_all = sum(allT[n]['ends'] == allS[n]['ends'] for n in allT) + sum(eT[k]['ends'] == eS[k]['ends'] for k in eT)
    res['rep_count'] = {'test_clips_same_rep_ends': f'{same}/{tot}', 'all_clips_same_rep_ends': f'{same_all}/{len(allT) + len(eT)}', 'diff': diff}
    # kappa vs mocap 3D on held-out Fit3D (same 2D, same reps): tuned T vs HT; standard P_side/H_side (P_front/H_front valgus)
    HT = fit3d_runs(f'{RT}/fit3d/HT', test_f)
    ref = {g: (fit3d_runs(f'{EV}/fit3d/P_{g}', test_f), fit3d_runs(f'{EV}/fit3d/H_{g}', test_f)) for g in ('side', 'front')}
    kap = {}
    for ex, keys in KEYS.items():
        for key in keys:
            for label, (P, H) in (('tuned', (F['tuned'], HT)), ('standard_gate_forced', ref['front' if key == 'squat_knee_valgus' else 'side'])):
                tp = fp = fn = tn = 0
                for n, p in P.items():
                    if idx[n]['exercise'] not in MAIN or MAIN[idx[n]['exercise']] != ex or n not in H: continue
                    hk = {(r['sf'], r['ef']): r for r in H[n]['reps']}
                    for r in p['reps']:
                        h = hk.get((r['sf'], r['ef']))
                        if h is None or r['w3'] is None or h['w3'] is None: continue
                        if label == 'tuned' and (r['a'] is None or key not in r['a'] or h['a'] is None or key not in h['a']): continue
                        if label != 'tuned' and (r['a'] is None or key not in r['a'] or h['a'] is None or key not in h['a']): continue
                        a, b = key in r['w'], key in h['w']
                        tp += a and b; fp += a and not b; fn += b and not a; tn += not a and not b
                k = kappa(tp, fp, fn, tn)
                kap[f'{ex}/{key}/{label}'] = {'n': tp + fp + fn + tn, 'app_fire': tp + fp, 'mocap_fire': tp + fn,
                                              'kappa': None if k is None else round(k, 3)}
    res['kappa_vs_mocap'] = kap
    # Post-hoc (added after the test run, not a prereg success criterion): the app gate judged no held-out Fit3D
    # squat/pushup rep, so the rows above cannot show correct-set false alarms there. Gate-free M / HM runs on the
    # held-out split, standard t vs tuned t: false alarm (all main-motion reps), detection (all Ex3D reps), kappa vs mocap.
    M = fit3d_runs(f'{RT}/fit3d/M', test_f); HM = fit3d_runs(f'{RT}/fit3d/HM', test_f)
    EM = {k: v for k, v in ex3d_runs(f'{RT}/ex3d/M').items() if k[0] not in TUNE_SETS}
    tv = {k: v['t'] for k, v in tune['rules'].items()}; ph = {}
    for ex, keys in KEYS.items():
        fq = [(quantities(M[n]['reps']), quantities(HM[n]['reps']) if n in HM and len(HM[n]['reps']) == len(M[n]['reps']) else None)
              for n in M if MAIN.get(idx[n]['exercise']) == ex]
        eq = [q for k, v in EM.items() if ex_of_set(k[0]) == ex for q in quantities(v['reps'])]
        for key in keys:
            for label, t in (('standard', STANDARD[key]), ('tuned', tv[key])):
                fa = [fires(q.get(key), t) for qs, _ in fq for q in qs]
                pairs = [(fires(a.get(key), t), fires(b.get(key), t)) for qs, hs in fq if hs for a, b in zip(qs, hs)
                         if a.get(key) is not None and b.get(key) is not None]
                de = [fires(q.get(key), t) for q in eq]
                tp = sum(a and b for a, b in pairs); fp = sum(a and not b for a, b in pairs)
                fn = sum(b and not a for a, b in pairs); tn = len(pairs) - tp - fp - fn
                k = kappa(tp, fp, fn, tn)
                ph[f'{ex}/{key}/{label}'] = {'t': t, 'fa': f'{sum(fa)}/{len(fa)}', 'fa_rate': round(sum(fa) / len(fa), 3) if fa else None,
                                             'det': f'{sum(de)}/{len(de)}', 'det_rate': round(sum(de) / len(de), 3) if de else None,
                                             'kappa_n': len(pairs), 'kappa': None if k is None else round(k, 3)}
    res['posthoc_gatefree'] = ph
    json.dump(res, open(out, 'w'), indent=1)
    for k, v in per.items():
        print(k, {x: v[x] for x in ('delivered', 'fa', 'fa_n', 'fa_rate', 'det', 'det_n', 'det_rate', 'variant_rate') if x in v},
              v.get('det_by_cam', ''), v.get('clip_fa', ''), v.get('clip_det', ''))
    print(res['rep_count'])
    for k, v in kap.items(): print(k, v)
    for k, v in ph.items(): print('posthoc', k, v)


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
