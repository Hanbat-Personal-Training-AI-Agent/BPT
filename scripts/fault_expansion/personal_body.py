"""Fit3D personal body through the app's calibration path (prereg 수정 2).

  personal_body.py RAW SMPL_NPZ SMPLX_NPZ OUT.json
Fit3D ships SMPL-X fits (train/<subj>/smplx/squat.json, `betas` per frame). The app's calibration gives SMPL-neutral β, so:
SMPL-X neutral rest mesh of the median β -> SMPL β by linear least squares on the 22 shared rest joints (pelvis-aligned,
ridge 1e-3) -> server/calibration_modal/body.py project_to_height(SMPL-X mesh height) -> h36m_joints -> bone_lengths_cm
(the same functions the calibration worker uses). SMPL_NPZ = bpt-weights smpl/smpl_neutral_h36m.npz (app asset).
"""
import json, os, sys
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'server', 'calibration_modal'))
import body  # noqa: E402


def smpl_beta_from_smplx(beta_x, smpl, smplx):
    vx = body.shaped_vertices(smplx['v_template'], smplx['shapedirs'][:, :, :10], beta_x)
    jx = (smplx['J_regressor'] @ vx)[:22]
    A = np.einsum('jv,vcb->jcb', smpl['J_regressor'], smpl['shapedirs'])[:22]  # (22, 3, 10)
    j0 = (smpl['J_regressor'] @ smpl['v_template'])[:22]
    A = A - A[:1]; rhs = (jx - jx[:1]) - (j0 - j0[:1])
    M = A.reshape(-1, 10)
    beta = np.linalg.solve(M.T @ M + 1e-3 * np.eye(10), M.T @ rhs.reshape(-1))
    return beta, body.height_m(vx), float(np.sqrt(np.mean(np.sum((A @ beta - rhs) ** 2, -1))))


def main(raw, smpl_npz, smplx_npz, out):
    smpl = dict(np.load(smpl_npz)); smplx = dict(np.load(smplx_npz, allow_pickle=True))
    res = {}
    for subj in sorted(os.listdir(f'{raw}/train')):
        p = f'{raw}/train/{subj}/smplx/squat.json'
        if not os.path.exists(p): continue
        beta_x = np.median(np.array(json.load(open(p))['betas'], float), 0)
        beta, height, rmse = smpl_beta_from_smplx(beta_x, smpl, smplx)
        beta_h = body.project_to_height(smpl['v_template'], smpl['shapedirs'], beta, height)
        joints = body.h36m_joints(body.shaped_vertices(smpl['v_template'], smpl['shapedirs'], beta_h), smpl['J_regressor_h36m'])
        seg = body.bone_lengths_cm(joints)
        res[f'{subj}_'] = {'segments': seg, 'height_m': round(height, 4), 'joint_fit_rmse_cm': round(rmse * 100, 2)}
        print(subj, 'height', round(height, 3), 'fit rmse cm', round(rmse * 100, 2), 'shoulder', seg['shoulder_width'], 'hip', seg['hip_width'],
              'thigh', seg['left_hip-left_knee'])
    json.dump({'byClip': res}, open(out, 'w'), indent=1)


if __name__ == '__main__':
    main(*sys.argv[1:5])
