# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors

"""Check the fitting verifier using physical and logical Revit-style connectors."""
import ast
from pathlib import Path
from types import SimpleNamespace

END = "end"


class Port:
    def __init__(self, owner, index, kind=END):
        self.Owner = owner
        self.Id = index
        self.ConnectorType = kind
        self.Domain = "piping"
        self.AllRefs = []

    @property
    def IsConnected(self):
        return any(peer.ConnectorType != "logical" for peer in self.AllRefs)


def connect(a, b):
    a.AllRefs.append(b)
    b.AllRefs.append(a)


def element(number, count, model_type=None):
    owner = SimpleNamespace(Id=SimpleNamespace(Value=number))
    ports = [Port(owner, i) for i in range(count)]
    if model_type:
        owner.MEPModel = SimpleNamespace(PartType=model_type, ConnectorManager=SimpleNamespace(Connectors=ports))
    return owner, ports


def verifier():
    script = Path(__file__).parents[1] / "beam_pipe_revit_dynamo.py"
    tree = ast.parse(script.read_text())
    functions = {"connector_key", "fitting_ports", "physical_peer", "verify_fitting_connections"}
    body = [node for node in tree.body
            if (isinstance(node, ast.FunctionDef) and node.name in functions)
            or (isinstance(node, ast.Assign)
                and any(isinstance(t, ast.Name) and t.id == "_PHYSICAL_CONNECTOR_TYPES" for t in node.targets))]
    context = {
        "ConnectorType": SimpleNamespace(End=END, Curve="curve", Physical="physical",
                                         Surface="surface", EndSurface="endsurface"),
        "Domain": SimpleNamespace(DomainPiping="piping"),
        "PartType": SimpleNamespace(Transition="transition"),
    }
    exec(compile(ast.Module(body=body, type_ignores=[]), str(script), "exec"), context)
    return context["verify_fitting_connections"]


def fixture():
    tee, tee_ports = element(1, 3, "tee")
    _, a = element(2, 2)
    _, b = element(3, 2)
    _, c = element(4, 2)
    transition, steps = element(5, 2, "transition")
    _, neighbor = element(6, 2, "elbow")
    connect(tee_ports[0], a[1])
    connect(tee_ports[1], b[0])
    connect(tee_ports[2], steps[0])
    connect(steps[1], c[0])
    connect(neighbor[0], a[0])
    tee_ports[2].AllRefs.append(Port(SimpleNamespace(Id=SimpleNamespace(Value=100)), 0, "logical"))
    return tee, tee_ports, a, transition, steps


def main():
    verify = verifier()
    expected = {(2, 1), (3, 0), (4, 0)}
    explicit = {1, 6}
    tee, _, _, _, _ = fixture()
    verify(tee, expected, explicit)

    for problem in ["unexpected pipe", "wrong end", "extra physical port", "valve"]:
        tee, ports, pipe, transition, steps = fixture()
        if problem == "unexpected pipe":
            _, extra = element(7, 2)
            connect(ports[0], extra[0])
        elif problem == "wrong end":
            ports[0].AllRefs.remove(pipe[1])
            pipe[1].AllRefs.remove(ports[0])
            connect(ports[0], pipe[0])
        elif problem == "extra physical port":
            steps.append(Port(transition, 2, "curve"))
        else:
            transition.MEPModel.PartType = "valve"
        try:
            verify(tee, expected, explicit)
        except ValueError:
            pass
        else:
            raise AssertionError("Accepted " + problem)
    print("Beam Dynamo fitting connection tests passed")


if __name__ == "__main__":
    main()
