#!/usr/bin/env python3
"""汇总 scripts/bench.sh 的多轮结果。

用法: bench-report.py <结果文件夹>       生成 report.md 与 results.json
      bench-report.py --patch <Package.swift>  给没有基准目标的旧版本补上
"""
import json
import platform
import re
import statistics as st
import subprocess
import sys
from pathlib import Path


def patch(p: Path):
    s = p.read_text()
    # 其他测试目标没有拷过来, 去掉它们的声明
    s = re.sub(r"\n *\.testTarget\([^\n]*\),", "", s)
    s = re.sub(r'\n *\.target\(name: "TestHarness"[^\n]*\),', "", s)
    i = s.rindex("    ],\n    swiftLanguageModes")
    add = '        .target(name: "TestHarness", path: "Tests/TestHarness"),\n        .testTarget(name: "DevelopFilmBench", dependencies: ["DevelopFilm", "TestHarness"]),\n'
    p.write_text(s[:i] + add + s[i:])


def sh(*a):
    return subprocess.run(a, capture_output=True, text=True).stdout.strip()


def report(d: Path):
    runs, units, order = {}, {}, []
    for f in sorted(d.glob("*.jsonl"), key=lambda f: (int(f.stem.split("-")[0]), int(f.stem.rsplit("-", 1)[1]))):
        ref = f.stem.rsplit("-", 1)[0]
        for line in f.read_text().splitlines():
            r = json.loads(line)
            n = r["name"]
            if n not in units:
                order.append(n)
            units[n] = r["unit"]
            # 每轮取中位数作为一个观测; 轮与轮之间的差别才是真正的噪声
            runs.setdefault(ref, {}).setdefault(n, []).append(st.median(r["samples"]))
    refs = list(runs)
    base = refs[0]
    label = {r: r.split("-", 1)[1] for r in refs}

    def spread(v):
        m = st.median(v)
        return (max(v) - min(v)) / m * 100 if m else 0

    warn = []
    busy = [x for r in refs for x in runs[r].get("_busy", [])]
    if max(busy, default=0) >= 15:
        warn.append(f"测量期间其他程序占用 CPU 最高 {max(busy):.0f}%")
    for n in ("参照-CPU", "参照-GPU", "参照(结束时)-CPU", "参照(结束时)-GPU"):
        v = [x for r in refs for x in runs[r].get(n, [])]
        if v and spread(v) > 15:
            warn.append(f"{n} 各轮相差 {spread(v):.0f}%, 机器忙闲不均")
    if min(len(runs[r].get("_busy", [])) for r in refs) < 3:
        warn.append("不足 3 轮")

    rows, worse = [], []
    for n in order:
        if n == "_busy":
            continue
        a = runs[base].get(n)
        cells = [n + ("" if units[n] == "ms" else f" ({units[n]})")]
        for r in refs:
            v = runs[r].get(n)
            if not v:
                cells.append("—")
                continue
            m = st.median(v)
            t = f"{m:.1f}" if m < 100 else f"{m:.0f}"
            if r != base and a:
                b = st.median(a)
                change = (m - b) / b * 100
                bad = change if units[n] != "帧/秒" else -change
                # 变化要同时超过 5% 且两组观测不重叠, 才算真的有变化
                apart = min(v) > max(a) or max(v) < min(a)
                if n.startswith("参照"):
                    t += f" ({change:+.0f}%)"
                elif apart and abs(change) > 5 and abs(m - b) > (0.3 if units[n] == "ms" else 0):
                    t += f" (**{change:+.0f}% {'变慢' if bad > 0 else '变快'}**)" if units[n] != "MB" else f" (**{change:+.0f}%**)"
                    if bad > 0:
                        worse.append(f"{label[r]}: {n} {b:.1f} → {m:.1f} {units[n]}")
                else:
                    t += f" ({change:+.0f}%)"
            cells.append(t + f" ±{spread(v) / 2:.0f}%")
        rows.append(cells)

    rounds = len(runs[base].get("_busy", []))
    out = [f"# 性能对照 {d.name}", "",
           f"- 机器: {sh('sysctl', '-n', 'machdep.cpu.brand_string')}, macOS {platform.mac_ver()[0]}, {int(sh('sysctl', '-n', 'hw.memsize') or 0) >> 30} GB",
           f"- {rounds} 轮交替运行, 取各轮中位数的中位数; ± 为各轮波动。未注明单位的是毫秒",
           "- 粗体表示变化超过 5% 且两边各轮数值完全不重叠; 其余视为测量噪声",
           f"- 可靠性: {'**不可靠** — ' + '; '.join(warn) if warn else '可靠'}", "",
           "| 项目 | " + " | ".join(label[r] + (" (基准)" if r == base else "") for r in refs) + " |", "|---|" + "---:|" * len(refs)]
    out += ["| " + " | ".join(c) + " |" for c in rows]
    out += ["", "## 结论", "", "\n".join("- 变慢: " + w for w in worse) if worse else "- 没有发现超出噪声的退步。"]
    (d / "report.md").write_text("\n".join(out) + "\n")
    (d / "results.json").write_text(json.dumps({"reliable": not warn, "warnings": warn, "units": units, "runs": {f"{r}": runs[r] for r in refs}}, ensure_ascii=False, indent=1))
    print("\n".join(out))
    print(f"\n✓ {d / 'report.md'}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--patch":
        patch(Path(sys.argv[2]))
    elif len(sys.argv) == 2:
        report(Path(sys.argv[1]))
    else:
        sys.exit(__doc__)
