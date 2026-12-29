#!/usr/bin/env python3
"""把 spektrafilm 的胶片/相纸 profile 与光谱表打包成 core/data/film.bin。

需要 Python 3.13 和 spektrafilm 源码 (GPLv3, profile 为 CC BY-SA 4.0):
    PYTHONPATH=<spektrafilm>/src python tools/build_film_data.py core/data core/tests

格式: b"DFFD" | u32 json 长度 | json 头 | f32/f16 小端数据。
同时用原版 Python 实现生成 golden.json, 供 Rust 移植做数值对照。
"""
import json, struct, sys
from pathlib import Path
import numpy as np
import spektrafilm
from spektrafilm.config import STANDARD_OBSERVER_CMFS, SPECTRAL_SHAPE
from spektrafilm.model.color_filters import custom_dichroic_filters
from spektrafilm.model.illuminants import standard_illuminant
from spektrafilm.profiles.io import load_profile
from spektrafilm.runtime.params_builder import init_params, digest_params
from spektrafilm.runtime.pipeline import SimulationPipeline
from spektrafilm.utils.gamut_compression import OutputGamutCompressSpec, spectral_locus_xy
from spektrafilm.utils.io import read_neutral_print_filters

out, tests = Path(sys.argv[1]), Path(sys.argv[2])
root = Path(spektrafilm.__file__).parent / "data"
blob, arrays = bytearray(), {}

def put(name, a, dtype="<f4"):
    a = np.asarray(a)
    while len(blob) % 4: blob.append(0)
    arrays[name] = {"offset": len(blob), "shape": list(a.shape), "half": dtype == "<f2"}
    blob.extend(np.ascontiguousarray(a).astype(dtype).tobytes())

spectra = np.load(root / "luts/spectral_upsampling/irradiance_xy_tc.npy")
put("spectra", spectra, "<f2")
put("cmfs", STANDARD_OBSERVER_CMFS[:])
put("locus", spectral_locus_xy())
put("dichroics", custom_dichroic_filters.filters)
put("wavelengths", SPECTRAL_SHAPE.wavelengths)

profiles, ills = [], {"TH-KG3"}
for f in sorted((root / "profiles").glob("*.json")):
    p = load_profile(f.stem); i, d = p.info, p.data
    ills |= {i.reference_illuminant, i.viewing_illuminant}
    s = f.stem
    put(s + ".sens", np.nan_to_num(10 ** np.asarray(d.log_sensitivity, float)))
    # NaN 密度在原实现里等价于该波长不透光
    put(s + ".dye", np.nan_to_num(np.asarray(d.channel_density, float), nan=0.0))
    base = np.asarray(d.base_density, float).copy()
    base[np.isnan(base) | np.isnan(np.asarray(d.channel_density, float)).any(1)] = 1e3
    put(s + ".base", base)
    put(s + ".logE", d.log_exposure)
    assert not np.isnan(np.asarray(d.density_curves, float)).any(), s
    put(s + ".curves", d.density_curves)
    if i.support == "film":
        put(s + ".layers", d.density_curves_layers)
        put(s + ".window", d.hanatos2025_adaptation_window_params)
    m = d.density_curves_model
    if len(m.centers):
        put(s + ".model", [m.centers, m.amplitudes, m.sigmas])
    profiles.append(dict(id=s, name=i.name, positive=i.type == "positive", paper=i.support == "paper" or i.stage == "printing",
        use=i.use, antihalation=i.antihalation, target_print=i.target_print,
        reference=i.reference_illuminant, viewing=i.viewing_illuminant))
for k in ills: put("ill." + k, standard_illuminant(k))
filters = {p: v["TH-KG3"] for p, v in read_neutral_print_filters().items() if "TH-KG3" in v}
head = json.dumps(dict(arrays=arrays, profiles=profiles, filters=filters)).encode()
head += b" " * (-(len(head) + 8) % 4)
out.mkdir(exist_ok=True, parents=True)
(out / "film.bin").write_bytes(b"DFFD" + struct.pack("<I", len(head)) + head + bytes(blob))

rgb = [[.184]*3, [.01]*3, [.9]*3, [3.]*3, [.5,.1,.05], [.05,.3,.08], [.03,.06,.4], [.45,.3,.2], [.8,.7,.1], [.2,.45,.7], [.9,.02,.02], [.001,.002,.004]]
cases = []
def run(film, paper, scan):
    p = init_params(film, paper)
    p.debug.lut_mode = True
    p.io.input_color_space = "ITU-R BT.2020"; p.io.output_color_space = "ITU-R BT.2020"
    p.io.output_cctf_encoding = False; p.io.scan_film = scan
    p.io.output_gamut_compress = OutputGamutCompressSpec(algorithm="off")
    o = SimulationPipeline(digest_params(p)).process(np.array([rgb]))
    cases.append(dict(film=film, paper=None if scan else paper, rgb=np.asarray(o)[0].tolist()))
films = [p["id"] for p in profiles if not p["paper"]]
for f in films:
    q = load_profile(f)
    if q.info.type == "positive": run(f, "kodak_portra_endura", True)
    else: run(f, q.info.target_print or "kodak_portra_endura", False)
run("kodak_portra_400", "kodak_2383", False); run("kodak_vision3_500t", "kodak_2383", False)
tests.mkdir(exist_ok=True, parents=True)
(tests / "golden.json").write_text(json.dumps(dict(input=rgb, cases=cases)))
print(len(blob) / 1e6, "MB", len(profiles), "profiles", ills, len(cases))
for p in profiles: print(p["id"], p["positive"], "paper" if p["paper"] else "film", p["use"], p["antihalation"], p["target_print"], p["reference"], p["viewing"])
