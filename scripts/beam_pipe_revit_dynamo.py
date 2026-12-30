# Copyright (c) 2026, Beam contributors
# Distributed under the repository's BSD license.
"""Dynamo Python 3 node for the Beam pipe-network exchange."""

import json
import math
import clr

clr.AddReference("RevitAPI")
clr.AddReference("RevitServices")

from Autodesk.Revit.DB import (
    BuiltInParameter, ConnectorType, Domain, Level, PartType, SubTransaction, Transaction,
    TransactionStatus, UnitTypeId, UnitUtils, XYZ,
)
from Autodesk.Revit.DB.Plumbing import Pipe, PipeType, PipingSystemType
from RevitServices.Persistence import DocumentManager


def to_internal(meters):
    if isinstance(meters, bool) or not isinstance(meters, (int, float)) or not math.isfinite(meters):
        raise ValueError("Expected a finite length in meters.")
    return UnitUtils.ConvertToInternalUnits(float(meters), UnitTypeId.Meters)


def point(coordinates):
    return XYZ(*(to_internal(coordinates[axis]) for axis in ("x", "y", "z")))


def align_tees(pipes, joints):
    originals = {key: (position, ports) for key, (kind, position, ports) in joints.items()
                 if kind == "tee"}
    if not originals:
        return

    def project(original, ports, key):
        run = pipes[ports[0][0]]
        start = run["start"]
        direction = run["end"].Subtract(start)
        squared_length = direction.DotProduct(direction)
        if squared_length == 0:
            raise ValueError("Tee run has coincident endpoints " + key)
        fraction = direction.DotProduct(original.Subtract(start)) / squared_length
        return start.Add(direction.Multiply(fraction)), fraction, squared_length

    # Project the accepted centers, using the previous pass's branch endpoints
    # for every projection. The residual bounds the final run alignment.
    convergence = to_internal(0.0000001)
    for _ in range(96):
        candidates = {key: project(original, ports, key) for key, (original, ports) in originals.items()}
        if all(candidate.DistanceTo(joints[key][1]) <= convergence
               for key, (candidate, _, _) in candidates.items()):
            break
        for key, (position, _, _) in candidates.items():
            _, ports = originals[key]
            branch, endpoint = ports[1]
            pipes[branch][endpoint] = position
            joints[key] = ("tee", position, ports)
    else:
        raise ValueError("Beam tee placement did not converge.")

    minimum_length = to_internal(0.00254)
    # Match the maximum radialTolerance used to accept joints in BeamPipeNetwork.
    maximum_shift = to_internal(0.025)
    for key, (original, _) in originals.items():
        _, fraction, squared_length = candidates[key]
        if squared_length <= minimum_length * minimum_length or not 0 < fraction < 1:
            raise ValueError("Tee is outside its adjusted run or the run is too short " + key)
        if joints[key][1].DistanceTo(original) > maximum_shift:
            raise ValueError("Tee placement would move more than 25 mm " + key)


def plan_network(payload):
    if (payload["schema"], payload["lengthUnit"], payload["projectCoordinateSystem"]) != (
        "beam.pipe-network", "m", "right_handed_xyz_z_up"
    ) or type(payload["version"]) is not int or payload["version"] not in (1, 2, 3):
        raise ValueError("Unsupported Beam exchange schema or coordinate system.")

    pipes = {}
    for pipe in payload["pipes"]:
        key = pipe["id"]
        if key in pipes:
            raise ValueError("Duplicate Beam pipe ID " + key)
        if payload["version"] == 3:
            if pipe.get("surface") not in (None, "unknown", "insulation", "metal"):
                raise ValueError("Unknown observed surface for " + key)
            observed = to_internal(pipe.get("measuredOutsideDiameterMeters"))
            metal = pipe.get("metalOutsideDiameterMeters")
            if observed <= 0 or (metal is not None and to_internal(metal) <= 0):
                raise ValueError("Expected a positive outside diameter for " + key)
        elif "surface" in pipe or "metalOutsideDiameterMeters" in pipe:
            raise ValueError("Pipe surface and metal outside diameter require Beam exchange version 3.")
        # Revit sizes the pipe from its explicitly assigned nominal size only.
        nominal = pipe.get("nominalDiameterMeters")
        if nominal is None:
            raise ValueError("Assign a nominal pipe size in Beam for " + key)
        diameter = to_internal(nominal)
        if diameter <= 0:
            raise ValueError("Assign a positive nominal pipe size in Beam for " + key)
        start, end = point(pipe["start"]), point(pipe["end"])
        pipes[key] = {
            "start": start,
            "end": end,
            "original_direction": end.Subtract(start),
            "diameter": diameter,
            "splits": [],
            "occupied": set(),
        }
    if not pipes and payload["version"] != 2:
        raise ValueError("The exchange contains no pipes.")

    joints = {}
    for joint in payload["acceptedJoints"]:
        key = joint["id"]
        kind = joint["kind"]
        ports = [(p["segmentID"], p["location"]) for p in joint["ports"]]
        expected = ("interior", "endpoint") if kind == "tee" else ("endpoint", "endpoint")
        actual = tuple("endpoint" if place in ("start", "end") else place for _, place in ports)
        if key in joints or kind not in ("elbow", "tee", "reducer") or actual != expected:
            raise ValueError("Invalid fitting definition " + key)
        if len({pipe_id for pipe_id, _ in ports}) != len(ports):
            raise ValueError("Repeating pipe on fitting " + key)
        position = point(joint["position"])
        joints[key] = (kind, position, ports)
        for pipe_id, place in ports:
            pipe = pipes[pipe_id]
            if place == "interior":
                pipe["splits"].append(key)
                continue
            if place in pipe["occupied"]:
                raise ValueError("Beam pipe endpoint is occupied more than once " + pipe_id)
            pipe["occupied"].add(place)
            pipe[place] = position
    align_tees(pipes, joints)
    plan = {}
    locations = {}
    # A split creates a connector on each side of the tee location.
    for pipe_id, pipe in pipes.items():
        start, end = pipe["start"], pipe["end"]
        direction = end.Subtract(start)
        if direction.GetLength() <= to_internal(0.00254):
            raise ValueError("Pipe is too short after fitting adjustment " + pipe_id)
        if direction.DotProduct(pipe["original_direction"]) <= 0:
            raise ValueError("Fitting adjustment reverses the Beam pipe axis " + pipe_id)
        splits = sorted(
            (direction.DotProduct(joints[key][1].Subtract(start)) / direction.DotProduct(direction), key, joints[key][1])
            for key in pipe["splits"]
        )
        points = [start] + [position for _, _, position in splits] + [end]
        fractions = [0.0] + [fraction for fraction, _, _ in splits] + [1.0]
        if any(a >= b for a, b in zip(fractions, fractions[1:])):
            raise ValueError("Tee is outside its run or overlaps another tee " + pipe_id)
        if any(a.DistanceTo(b) <= to_internal(0.00254) for a, b in zip(points, points[1:])):
            raise ValueError("A tee creates a pipe shorter than Revit permits " + pipe_id)
        plan[pipe_id] = (pipe["diameter"], points)
        locations[(pipe_id, "start")] = [0]
        locations[(pipe_id, "end")] = [len(points) - 2]
        for index, (_, key, _) in enumerate(splits):
            locations[(pipe_id, key)] = [index, index + 1]
    return plan, joints, locations


def unit_vector(coordinates):
    components = [coordinates[axis] for axis in ("x", "y", "z")]
    if any(type(value) not in (int, float) or not math.isfinite(value) for value in components):
        raise ValueError("Expected a finite direction.")
    direction = XYZ(*components)
    length = direction.GetLength()
    if abs(length - 1) > 0.002:
        raise ValueError("Expected a unit direction.")
    return direction.Multiply(1 / length)


def plan_equipment(payload):
    if payload["version"] == 3 and "equipment" not in payload:
        return {}
    if payload["version"] == 1:
        if "equipment" in payload:
            raise ValueError("Equipment requires Beam exchange version 2.")
        return {}
    bodies = payload["equipment"]
    if not isinstance(bodies, list) or not 1 <= len(bodies) <= 256:
        raise ValueError("Expected 1 to 256 confirmed equipment boxes.")
    result = {}
    for body in bodies:
        key = body["id"]
        if not isinstance(key, str) or not key or key in result:
            raise ValueError("Invalid or duplicate Beam equipment ID.")
        along, up, across = (unit_vector(body[axis]) for axis in ("along", "up", "across"))
        if abs(along.DotProduct(up)) > 0.002 or along.CrossProduct(up).DistanceTo(across) > 0.002:
            raise ValueError("Equipment axes must form a right-handed orthonormal basis " + key)
        # Build an exactly orthogonal profile from the validated oriented axes.
        across = along.CrossProduct(up)
        across = across.Multiply(1 / across.GetLength())
        up = across.CrossProduct(along)
        size = tuple(to_internal(body["dimensionsMeters"][axis]) for axis in ("x", "y", "z"))
        if any(not to_internal(0.019999) <= n <= to_internal(3.000001) for n in size):
            raise ValueError("Equipment dimensions must be between 20 mm and 3 m " + key)

        center = point(body["center"])
        face_center = center.Subtract(across.Multiply(size[2] / 2))
        x, y = along.Multiply(size[0] / 2), up.Multiply(size[1] / 2)
        corners = (
            face_center.Subtract(x).Subtract(y), face_center.Add(x).Subtract(y),
            face_center.Add(x).Add(y), face_center.Subtract(x).Add(y),
        )
        ports = body["ports"]
        if not isinstance(ports, list) or not 1 <= len(ports) <= 256:
            raise ValueError("Expected 1 to 256 equipment port axes " + key)
        guides = []
        for port in ports:
            origin = point(port["position"])
            if origin.DistanceTo(center) > math.hypot(*size) + to_internal(0.000001):
                raise ValueError("Equipment port is outside the measured body vicinity " + key)
            direction = unit_vector(port["outward"])
            guides.append((origin, origin.Add(direction.Multiply(to_internal(0.16)))))
        result[key] = (corners, across, size[2], guides)
    return result


def create_equipment(doc, key, geometry):
    from Autodesk.Revit.DB import (
        BuiltInCategory, CurveLoop, DirectShape, DirectShapeTargetViewType, ElementId,
        GeometryCreationUtilities, GeometryObject, Line,
    )
    from System.Collections.Generic import List

    corners, across, depth, guides = geometry
    profile = CurveLoop()
    for start, end in zip(corners, corners[1:] + corners[:1]):
        profile.Append(Line.CreateBound(start, end))
    profiles = List[CurveLoop]()
    profiles.Add(profile)
    shape = List[GeometryObject]()
    shape.Add(GeometryCreationUtilities.CreateExtrusionGeometry(profiles, across, depth))
    for start, end in guides:
        shape.Add(Line.CreateBound(start, end))
    body = DirectShape.CreateElement(doc, ElementId(BuiltInCategory.OST_GenericModel))
    body.ApplicationId = "org.beam"
    body.ApplicationDataId = key
    body.SetShape(shape, DirectShapeTargetViewType.Default)
    return body


def free_connector(pipe, position):
    connectors = [
        connector for connector in pipe.ConnectorManager.Connectors
        if connector.ConnectorType == ConnectorType.End and connector.Domain == Domain.DomainPiping
        and not connector.IsConnected
    ]
    if not connectors:
        raise ValueError("No free pipe connector at the Beam joint.")
    connector = min(connectors, key=lambda candidate: candidate.Origin.DistanceTo(position))
    if connector.Origin.DistanceTo(position) > to_internal(0.0001):
        raise ValueError("A routing operation moved the connector for another Beam joint.")
    return connector


_PHYSICAL_CONNECTOR_TYPES = (
    ConnectorType.End, ConnectorType.Curve, ConnectorType.Physical,
    ConnectorType.Surface, ConnectorType.EndSurface,
)


def connector_key(connector):
    return connector.Owner.Id.Value, connector.Id


def fitting_ports(fitting, count):
    ports = [port for port in fitting.MEPModel.ConnectorManager.Connectors
             if port.Domain == Domain.DomainPiping and port.ConnectorType in _PHYSICAL_CONNECTOR_TYPES]
    if len(ports) != count or any(port.ConnectorType != ConnectorType.End for port in ports):
        raise ValueError("Revit created a fitting with unexpected physical piping ports.")
    return ports


def physical_peer(port):
    references = [peer for peer in port.AllRefs
                  if peer.Owner.Id.Value != port.Owner.Id.Value and peer.Domain == Domain.DomainPiping
                  and peer.ConnectorType in _PHYSICAL_CONNECTOR_TYPES]
    if not port.IsConnected or len(references) != 1:
        raise ValueError("A Beam fitting port must have one physical piping connection.")
    return references[0]


def verify_fitting_connections(fitting, expected, explicit_fitting_ids):
    # Follow each physical branch independently. An expected pipe end is terminal;
    # the opposite end may host another accepted fitting on the same run.
    reached = set()
    visited = set(explicit_fitting_ids)
    for port in fitting_ports(fitting, len(expected)):
        while True:
            peer = physical_peer(port)
            if connector_key(physical_peer(peer)) != connector_key(port):
                raise ValueError("A Beam fitting connection was not reciprocal.")
            key = connector_key(peer)
            if peer.ConnectorType == ConnectorType.End and key in expected:
                reached.add(key)
                break
            model = getattr(peer.Owner, "MEPModel", None)
            if key[0] in visited or getattr(model, "PartType", None) != PartType.Transition:
                raise ValueError("A Beam fitting connects to an unexpected element or pipe end.")
            # Revit can insert a two-port size transition between a tee and its pipe.
            visited.add(key[0])
            ports = fitting_ports(peer.Owner, 2)
            exits = [candidate for candidate in ports if connector_key(candidate) != key]
            if len(exits) != 1:
                raise ValueError("Revit's transition used an unexpected connector.")
            port = exits[0]
    if reached != expected:
        raise ValueError("Revit did not connect exactly the requested Beam pipe ends.")


def import_network(doc, path, system_type, pipe_type, level):
    with open(path, encoding="utf-8-sig") as file:
        payload = json.load(file)
    plan, joints, locations = plan_network(payload)
    equipment = plan_equipment(payload)
    if plan:
        if not isinstance(system_type, PipingSystemType) or not isinstance(pipe_type, PipeType) or not isinstance(level, Level):
            raise ValueError("Choose a piping system type, pipe type and level from the current document.")
        if not all(element.Document.Equals(doc) for element in (system_type, pipe_type, level)):
            raise ValueError("The piping system type, pipe type and level must come from the current document.")

    transaction = SubTransaction(doc) if doc.IsModifiable else Transaction(doc, "Import Beam pipe network")
    pipes = {}
    fittings = {}
    bodies = {}
    requested_endpoints = {}
    context = "transaction"
    if transaction.Start() != TransactionStatus.Started:
        raise RuntimeError("Could not start the Beam import transaction.")
    try:
        for pipe_id, (diameter, points) in plan.items():
            context = "pipe " + pipe_id
            pieces = []
            for start, end in zip(points, points[1:]):
                pipe = Pipe.Create(doc, system_type.Id, pipe_type.Id, level.Id, start, end)
                parameter = pipe.get_Parameter(BuiltInParameter.RBS_PIPE_DIAMETER_PARAM)
                if parameter is None:
                    raise ValueError("Revit did not expose the nominal pipe diameter.")
                if abs(parameter.AsDouble() - diameter) > 1e-7:
                    if parameter.IsReadOnly or not parameter.Set(diameter):
                        raise ValueError("Revit rejected the assigned nominal pipe diameter.")
                pieces.append(pipe)
            pipes[pipe_id] = pieces

        doc.Regenerate()
        for key, (kind, position, ports) in joints.items():
            context = "joint " + key
            connectors = []
            for pipe_id, place in ports:
                indices = locations[(pipe_id, key if place == "interior" else place)]
                connectors.extend(free_connector(pipes[pipe_id][index], position) for index in indices)
            requested_endpoints[key] = {connector_key(connector) for connector in connectors}
            if kind == "elbow":
                fitting = doc.Create.NewElbowFitting(*connectors)
            elif kind == "tee":
                fitting = doc.Create.NewTeeFitting(*connectors)
            else:
                fitting = doc.Create.NewTransitionFitting(*connectors)
            if fitting is None:
                raise ValueError("Revit did not create the specified fitting.")
            fittings[key] = fitting
            doc.Regenerate()

        fitting_ids = {fitting.Id.Value for fitting in fittings.values()}
        for key, fitting in fittings.items():
            context = "connections for " + key
            verify_fitting_connections(fitting, requested_endpoints[key], fitting_ids)

        for key, geometry in equipment.items():
            context = "equipment " + key
            bodies[key] = create_equipment(doc, key, geometry)

        context = "transaction commit"
        if transaction.Commit() != TransactionStatus.Committed:
            raise RuntimeError("Revit did not commit the Beam import.")
    except Exception as error:
        if transaction.GetStatus() == TransactionStatus.Started:
            transaction.RollBack()
        raise RuntimeError("Beam import failed at {}: {}".format(context, error)) from error

    result = {
        "pipes": {key: [pipe.Id.Value for pipe in pieces] for key, pieces in pipes.items()},
        "fittings": {key: fitting.Id.Value for key, fitting in fittings.items()},
    }
    if equipment:
        result["equipment"] = {key: body.Id.Value for key, body in bodies.items()}
    return result


OUT = None
if IN[4] is True:
    OUT = import_network(
        DocumentManager.Instance.CurrentDBDocument, IN[0],
        UnwrapElement(IN[1]), UnwrapElement(IN[2]), UnwrapElement(IN[3]),
    )
