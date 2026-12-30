"""Compare paired Beam observations. Group matched A/B samples by object, route and target."""
import argparse
import json
import math
import statistics
import sys
from collections import defaultdict

ARMS = ("A", "B")
GROUP_FIELDS = ("object", "route", "target")
ERROR_METRICS = ("signed_error_mm", "absolute_error_mm")
METRICS = (*ERROR_METRICS, "refused", "wrong_layer")


def distribution(values):
    ordered = sorted(v for v in values if v is not None)
    n = len(ordered)
    return {
        "count": n, "min": ordered[0] if n else None,
        "median": statistics.median(ordered) if n else None,
        "p95": ordered[math.ceil(0.95 * n) - 1] if n else None,
        "max": ordered[-1] if n else None,
    }


def rate(count, total):
    return {"numerator": count, "denominator": total, "fraction": count / total if total else None}


def finite_number(value):
    return type(value) in (int, float) and math.isfinite(value)


def observation(row):
    status = row.get("status")
    if status not in ("hit", "wrong_layer", "refused", "missing"):
        raise ValueError("invalid status")
    reference = row.get("reference_mm")
    value = row.get("measured_mm")
    if not finite_number(reference):
        raise ValueError("finite reference_mm required")
    error = None
    if status in ("hit", "wrong_layer"):
        if not finite_number(value):
            raise ValueError("finite measured_mm required for a hit")
        error = value - reference
    elif value is not None:
        raise ValueError("missing or refused measurement must be null")
    resources = row.get("resources", {})
    if not isinstance(resources, dict) or any(
        not isinstance(k, str) or not k.strip() or not finite_number(v) or v < 0
        for k, v in resources.items()
    ):
        raise ValueError("resources must map metric names to finite nonnegative numbers")
    if status == "missing" and resources:
        raise ValueError("missing attempt contains resource measurements")
    return {
        "status": status, "measured_mm": value, "signed_error_mm": error,
        "absolute_error_mm": abs(error) if error is not None else None,
        "refused": None if status == "missing" else int(status == "refused"),
        "wrong_layer": None if status == "missing" else int(status == "wrong_layer"),
        "resources": dict(resources),
    }


def summarize_arm(observations, resources):
    attempted = [o for o in observations if o["status"] != "missing"]
    return {
        "attempted": len(attempted), "missing": len(observations) - len(attempted),
        "refusal_rate": rate(sum(o["refused"] for o in attempted), len(attempted)),
        "wrong_layer_rate": rate(sum(o["wrong_layer"] for o in attempted), len(attempted)),
        **{m: distribution(o[m] for o in attempted) for m in ERROR_METRICS},
        "resources": {k: distribution(o["resources"].get(k) for o in attempted) for k in resources},
    }


def difference(a, b):
    return None if a is None or b is None else b - a


def summarize_group(key, reference, repeats):
    missing = observation({"status": "missing", "reference_mm": reference})
    resources = sorted({k for _, arms in repeats.values() for o in arms.values() for k in o["resources"]})
    pairs = []
    one_sided = {"A": 0, "B": 0}
    completed = 0
    for repeat, (order, arms) in sorted(repeats.items()):
        a, b = (arms.get(arm, missing) for arm in ARMS)
        if a["status"] != "missing" and b["status"] != "missing":
            completed += 1
        hit_a, hit_b = a["measured_mm"] is not None, b["measured_mm"] is not None
        if hit_a != hit_b:
            one_sided["A" if hit_a else "B"] += 1
        changes = {m: difference(a[m], b[m]) for m in METRICS}
        changes["resources"] = {k: difference(a["resources"].get(k), b["resources"].get(k)) for k in resources}
        pairs.append({"repeat": repeat, "order": order, "A": a, "B": b, "change": changes})
    deltas = {m: distribution(p["change"][m] for p in pairs) for m in METRICS}
    deltas["resources"] = {k: distribution(p["change"]["resources"][k] for p in pairs) for k in resources}
    series = "extended"
    if completed < 3:
        series = "incomplete"
    elif completed == 3:
        series = "pilot"
    return {
        **dict(zip(GROUP_FIELDS, key)), "reference_mm": reference,
        "completed_pairs": completed, "series": series,
        "arms": {arm: summarize_arm([p[arm] for p in pairs], resources) for arm in ARMS},
        "one_sided_hit": one_sided, "paired_changes": deltas, "pairs": pairs,
    }


def summarize(rows: list[dict]) -> dict:
    if not isinstance(rows, list) or not rows:
        raise ValueError("expected a nonempty JSON array of observations")
    groups = defaultdict(dict)
    references = {}
    for index, row in enumerate(rows, 1):
        try:
            if not isinstance(row, dict):
                raise ValueError("expected an object")
            key = tuple(row.get(k) for k in GROUP_FIELDS)
            if any(not isinstance(v, str) or not v.strip() for v in key):
                raise ValueError("object, route and target identifiers required")
            repeat, order, arm = (row.get(k) for k in ("repeat", "order", "arm"))
            if type(repeat) != int or repeat < 1 or arm not in ARMS or order not in ("AB", "BA"):
                raise ValueError("invalid repeat, arm or order")
            obs = observation(row)
            ref = row["reference_mm"]
            if references.setdefault(key, ref) != ref:
                raise ValueError("inconsistent reference for target")
            previous_order, arms = groups[key].setdefault(repeat, (order, {}))
            if previous_order != order:
                raise ValueError("inconsistent order within pair")
            if arm in arms:
                raise ValueError("duplicate repeat and arm for target")
            arms[arm] = obs
        except ValueError as exc:
            raise ValueError(f"row {index}: {exc}") from exc
    return {
        "schema_version": 1,
        "groups": [summarize_group(k, references[k], groups[k]) for k in sorted(groups)],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rows", help="JSON array file, or - for stdin")
    args = parser.parse_args()
    try:
        if args.rows == "-":
            rows = json.load(sys.stdin)
        else:
            with open(args.rows, encoding="utf-8") as stream:
                rows = json.load(stream)
        print(json.dumps(summarize(rows), ensure_ascii=False, indent=2, allow_nan=False))
    except (OSError, ValueError, OverflowError) as exc:
        parser.exit(2, f"beam_quality_report: {exc}\n")


if __name__ == "__main__":
    main()
