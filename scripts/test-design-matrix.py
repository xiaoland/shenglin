#!/usr/bin/env python3
"""检查文档中的定性 FR–DP 矩阵。实际影响关系需要结合实现和行为验证。"""
import re
from graphlib import CycleError, TopologicalSorter
from pathlib import Path

doc = Path(__file__).resolve().parents[1] / "docs/product-tdd/axiomatic-design.md"
text = doc.read_text()
requirements = re.findall(r"^\| ([A-Z]) \|", text, re.MULTILINE)
block = text.split("\n```text\nFR  ", 1)[1].split("\n```", 1)[0]
header, *rows = [line.split() for line in block.splitlines()]
if header != requirements or len(header) != len(set(header)) or [row[0] for row in rows] != header:
    raise SystemExit("FR 和 DP 须一一对应，且行列顺序相同")
if any(len(row) != len(header) + 1 or set(row[1:]) - {"X", ".", "+", "-"} for row in rows):
    raise SystemExit("矩阵列数或符号有误")


def check(label, markers):
    dependencies = {}
    above = []
    print(f"{label}\nFR  {' '.join(header)}")
    for i, (fr, *cells) in enumerate(rows):
        hits = [cell in markers for cell in cells]
        if not hits[i]:
            raise SystemExit(f"{fr} 缺少主设计参数")
        print(fr, "  ", " ".join("X" if hit else "." for hit in hits), sep="")
        dependencies[fr] = [dp for dp, hit in zip(header, hits) if hit and dp != fr]
        above.extend(f"{dp}→{fr}" for dp in header[i + 1:] if dp in dependencies[fr])

    total = len(header) + sum(map(len, dependencies.values()))
    print(f"非零 {total}，上三角 {len(above)}", *above)
    try:
        order = list(TopologicalSorter(dependencies).static_order())
    except CycleError as error:
        print("存在环", " → ".join(error.args[1]))
        return "耦合"
    if above:
        print("可行顺序", *order)
        return "需要重排"
    return "对角阵" if total == len(header) else "下三角阵"


before = check("重构前", {"X", "-"})
after = check("重构后", {"X", "+"})
print(f"{before} → {after}")
if before != "耦合" or after not in {"对角阵", "下三角阵"}:
    raise SystemExit("请核对基线、影响关系和调节顺序")
