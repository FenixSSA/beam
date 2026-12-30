# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors

"""Exercise the Dynamo geometry planner outside Revit using its XYZ interface."""
import ast
import json
import math
from tempfile import TemporaryDirectory
from pathlib import Path
from types import SimpleNamespace
from typing import NamedTuple


class XYZ(NamedTuple):
    x: float
    y: float
    z: float

    def Subtract(self, other):
        return XYZ(*(a - b for a, b in zip(self, other)))

    def Add(self, other):
        return XYZ(*(a + b for a, b in zip(self, other)))

    def Multiply(self, factor):
        return XYZ(*(v * factor for v in self))

    def DotProduct(self, other):
        return sum(a * b for a, b in zip(self, other))

    def CrossProduct(self, other):
        return XYZ(self.y * other.z - self.z * other.y,
                   self.z * other.x - self.x * other.z,
                   self.x * other.y - self.y * other.x)

    def GetLength(self):
        return math.sqrt(self.DotProduct(self))

    def DistanceTo(self, other):
        return self.Subtract(other).GetLength()


def planner(script):
    tree = ast.parse(script.read_text())
    names = {"to_internal", "point", "align_tees", "plan_network",
             "unit_vector", "plan_equipment", "import_network"}
    definitions = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
    globals = {"json": json, "math": math, "XYZ": XYZ, "UnitTypeId": SimpleNamespace(Meters="m"),
               "UnitUtils": SimpleNamespace(ConvertToInternalUnits=lambda value, _: value / 0.3048)}
    exec(compile(ast.Module(body=definitions, type_ignores=[]), str(script), "exec"), globals)
    return globals


def point(values):
    return dict(zip(("x", "y", "z"), values))


def network(segments, joints):
    return {
        "schema": "beam.pipe-network", "version": 1, "lengthUnit": "m",
        "projectCoordinateSystem": "right_handed_xyz_z_up",
        "pipes": [{"id": key, "start": point(start), "end": point(end), "nominalDiameterMeters": 0.1}
                  for key, (start, end) in segments.items()],
        "acceptedJoints": [{"id": key, "kind": kind, "position": point(position),
                            "ports": [{"segmentID": pipe, "location": place} for pipe, place in ports]}
                           for key, kind, position, ports in joints],
    }


def check_tees(plan, payload):
    geometry, joints, locations = plan(payload)
    for key, (kind, center, ports) in joints.items():
        if kind != "tee":
            continue
        run, branch = ports
        pieces = geometry[run[0]][1]
        left, right = locations[(run[0], key)]
        a, b = pieces[left], pieces[right + 1]
        direction = b.Subtract(a)
        projected = a.Add(direction.Multiply(center.Subtract(a).DotProduct(direction) / direction.DotProduct(direction)))
        assert center.DistanceTo(projected) * 0.3048 < 1e-7, "A tee bends the straight run"
        assert center == pieces[right]
        assert center == geometry[branch[0]][1][0 if branch[1] == "start" else -1], "Branch disconnected from tee"
    return joints


def verify_equipment(api, export_path):
    center, along, up, across = XYZ(13, 21, 32), XYZ(0, 1, 0), XYZ(0, 0, 1), XYZ(1, 0, 0)
    size = (0.4, 0.6, 0.8)
    payload = network({}, [])
    payload["version"] = 2
    ports = []
    for axis, dimension in zip((along, up, across), size):
        for sign in (1, -1):
            ports.append({"position": point(center.Add(axis.Multiply(sign * dimension / 2))),
                          "outward": point(axis.Multiply(sign))})
    payload["equipment"] = [
        {"id": "box", "center": point(center), "along": point(along), "up": point(up),
         "across": point(across), "dimensionsMeters": point(size), "ports": ports}
    ]
    if export_path:
        payload = json.loads(export_path.read_text())
    assert api["plan_network"](payload) == ({}, {}, {})
    [(key, geometry)] = api["plan_equipment"](payload).items()
    corners, normal, depth, guides = geometry
    restored_center = corners[0].Add(corners[2]).Multiply(0.5).Add(normal.Multiply(depth / 2))
    assert restored_center.Multiply(0.3048).DistanceTo(center) < 1e-6
    assert abs(depth * 0.3048 - size[2]) < 1e-6
    assert abs(corners[0].DistanceTo(corners[1]) * 0.3048 - size[0]) < 1e-6
    assert abs(corners[1].DistanceTo(corners[2]) * 0.3048 - size[1]) < 1e-6
    assert normal.DistanceTo(across) < 1e-6 and len(guides) == 6
    for (origin, end), port in zip(guides, ports):
        assert origin.Multiply(0.3048).DistanceTo(XYZ(*port["position"].values())) < 1e-6
        assert end.Subtract(origin).Multiply(0.3048).DistanceTo(XYZ(*port["outward"].values()).Multiply(0.16)) < 1e-6

    bad = json.loads(json.dumps(payload))
    bad["equipment"][0]["across"] = point(across.Multiply(-1))
    try:
        api["plan_equipment"](bad)
    except ValueError as error:
        assert "right-handed" in str(error)
    else:
        raise AssertionError("A reflected box cannot be imported")

    mixed = network({"run": ((0, 0, 0), (1, 0, 0))}, [])
    mixed.update(version=2, equipment=payload["equipment"])
    assert set(api["plan_network"](mixed)[0]) == {"run"}
    assert api["plan_equipment"](mixed) == {key: geometry}

    class Transaction:
        def __init__(self, *_):
            self.status = None
            transactions.append(self)

        def Start(self):
            self.status = "started"
            return self.status

        def Commit(self):
            self.status = "committed"
            return self.status

        def GetStatus(self):
            return self.status

        def RollBack(self):
            self.status = "rolled back"

    def create_equipment(doc, body_id, values):
        assert body_id == key and values == geometry
        return SimpleNamespace(Id=SimpleNamespace(Value=42))

    def failed_equipment(*_):
        raise ValueError("Revit rejected this body")

    transactions = []
    api.update(Transaction=Transaction, TransactionStatus=SimpleNamespace(Started="started", Committed="committed"),
               create_equipment=create_equipment)
    doc = SimpleNamespace(IsModifiable=False, Regenerate=lambda: None)
    with TemporaryDirectory() as directory:
        path = Path(directory) / "beam.json"
        path.write_text(json.dumps(payload))
        result = api["import_network"](doc, path, None, None, None)
        assert result == {"pipes": {}, "fittings": {}, "equipment": {key: 42}}
        assert transactions[-1].status == "committed"
        api["create_equipment"] = failed_equipment
        try:
            api["import_network"](doc, path, None, None, None)
        except RuntimeError as error:
            assert "equipment " + key in str(error)
        else:
            raise AssertionError("The failed import should report its body")
        assert transactions[-1].status == "rolled back"


def verify_diameters(api, export_path):
    if export_path:
        exported = json.loads(export_path.read_text())
        [segment] = exported["pipes"]
        assert exported["version"] == 3 and segment["surface"] == "insulation"
        assert abs(segment["measuredOutsideDiameterMeters"] - 0.110) < 1e-7
        assert abs(segment["metalOutsideDiameterMeters"] - 0.089) < 1e-7
        planned = api["plan_network"](exported)
        assert abs(planned[0][segment["id"]][0] * 0.3048 - 0.080) < 1e-7
        assert api["plan_equipment"](exported) == {}
    payload = network({"a": ((0, 0, 0), (1, 0, 0))}, [])
    payload["version"] = 3
    pipe = payload["pipes"][0]
    pipe.update(surface="insulation", measuredOutsideDiameterMeters=0.165, metalOutsideDiameterMeters=0.114)
    plan = api["plan_network"](payload)
    assert abs(plan[0]["a"][0] * 0.3048 - 0.100) < 1e-8
    assert api["plan_equipment"](payload) == {}
    for field, value in (("surface", "new-type"), ("metalOutsideDiameterMeters", -1),
                         ("measuredOutsideDiameterMeters", 0), ("nominalDiameterMeters", None)):
        invalid = json.loads(json.dumps(payload))
        invalid["pipes"][0][field] = value
        try:
            api["plan_network"](invalid)
        except ValueError:
            pass
        else:
            raise AssertionError("Invalid diameter data accepted: " + field)
    del pipe["nominalDiameterMeters"]
    try:
        api["plan_network"](payload)
    except ValueError as error:
        assert "nominal" in str(error)
    else:
        raise AssertionError("A measured or metal outside diameter cannot supply a missing DN")


def main(script, export_path=None, diameter_path=None):
    api = planner(script)
    plan = api["plan_network"]
    skewed = network(
        {"run": ((0, 0, 0), (0, 1, 0)), "next": ((0.006, 1.08, 0), (0.006, 2, 0)),
         "branch": ((0, 0.5, 0.09), (0, 0.5, 0.9))},
        [("split", "tee", (0, 0.5, 0), [("run", "interior"), ("branch", "start")]),
         ("transition", "reducer", (0.003, 1.04, 0), [("run", "end"), ("next", "start")])],
    )
    check_tees(plan, skewed)
    verify_diameters(api, diameter_path)
    loop = network(
        {"a": ((0, -0.5, .006), (0, 1, .006)), "b": ((-.5, 1, 0), (1, 1, 0)),
         "c": ((1, 1.5, 0), (1, 0, 0)), "d": ((1.5, 0, 0), (0, 0, 0))},
        [("tee-a", "tee", (0, 0, .006), [("a", "interior"), ("d", "end")]),
         ("tee-b", "tee", (0, 1, 0), [("b", "interior"), ("a", "end")]),
         ("tee-c", "tee", (1, 1, 0), [("c", "interior"), ("b", "end")]),
         ("tee-d", "tee", (1, 0, 0), [("d", "interior"), ("c", "end")])],
    )
    check_tees(plan, loop)
    skewed["acceptedJoints"][0]["position"]["x"] = 0.08
    try:
        plan(skewed)
    except ValueError as failure:
        assert "25 mm" in str(failure)
    else:
        raise AssertionError("An inconsistent tee location should be rejected")
    # Independent 24 mm elbow trims can cross on a corrected 42 mm barrel.
    # This geometry comes from an accepted, reopened Swift Beam exchange.
    reversal = network(
        {"short": ((0, 0, 0), (0.042, 0, 0)),
         "above": ((0.024, 0.10, 0), (0.024, 0.50, 0)),
         "below": ((0.018, -0.10, 0), (0.018, -0.50, 0))},
        [("left", "elbow", (0.024, 0, 0), [("short", "start"), ("above", "start")]),
         ("right", "elbow", (0.018, 0, 0), [("short", "end"), ("below", "start")])],
    )
    try:
        plan(reversal)
    except ValueError as failure:
        assert "reverses the Beam pipe axis short" in str(failure)
    else:
        raise AssertionError("Endpoint trims may not reverse the corrected Beam axis")

    verify_equipment(api, export_path)
    print("Beam Dynamo tee alignment, diameter and equipment geometry tests passed")


if __name__ == "__main__":
    import sys

    script_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).parents[1] / "beam_pipe_revit_dynamo.py"
    main(script_path, Path(sys.argv[2]) if len(sys.argv) > 2 else None,
         Path(sys.argv[3]) if len(sys.argv) > 3 else None)
