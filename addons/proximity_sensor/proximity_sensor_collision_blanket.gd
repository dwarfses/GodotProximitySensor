@tool
class_name ProximitySensorCollisionBlanket
extends RefCounted
## Builds a watertight ConcavePolygonShape3D "Collision Blanket" (CW front-face winding
## for Godot/Jolt Physics) and optional wireframe edge segments from a ProximitySensor ray grid.
##
## Two normal-enhanced build modes:
## - PER_VERTEX (Triangle): Watertight Phong/Hermite normal-curved triangle mesh connecting
##   every 2x2 ray cell through a tangent-projected center vertex.
## - PER_FACE (Square): Single connected watertight square-tile mesh where every ray hit
##   is the center of a square face whose height and tilt are driven by (P, N) (works even for 1x1).

enum Mode {
	PER_VERTEX = 0,
	PER_FACE = 1,
}

# Exact second-order Hermite/quadratic curvature blend (chord at -h, tangent plane at +h -> midpoint 0).
const _PHONG_BLEND: float = 0.5


## Builds `faces` (PackedVector3Array of triangles) and optionally `edges` (line pairs)
## from a WxH ray grid. Returns `{ "faces": PackedVector3Array, "edges": PackedVector3Array }`.
static func build(
	grid_size: Vector2i,
	points: PackedVector3Array,
	normals: PackedVector3Array,
	hits: PackedByteArray,
	fallback_normal: Vector3,
	mode: int = Mode.PER_VERTEX,
	max_edge_length: float = 0.0,
	collect_edges: bool = false,
	sensor_basis: Basis = Basis.IDENTITY,
	base_cell_size: float = 0.25,
	is_perspective: bool = false,
	distances: PackedFloat32Array = PackedFloat32Array(),
	fov_deg: float = 60.0
) -> Dictionary:
	var faces := PackedVector3Array()
	var edges := PackedVector3Array()

	var gx := grid_size.x
	var gy := grid_size.y
	var count := gx * gy
	if gx < 1 or gy < 1 or points.size() < count or normals.size() < count or hits.size() < count:
		return { "faces": faces, "edges": edges }

	if hits.count(0) == hits.size():
		return { "faces": faces, "edges": edges }

	var ref_fallback := fallback_normal.normalized() if fallback_normal.length_squared() > 1e-6 else Vector3.UP
	var max_edge_sq := max_edge_length * max_edge_length if max_edge_length > 0.0 else 0.0

	if mode == Mode.PER_FACE:
		_build_per_face_squares(
			gx, gy, points, normals, hits, ref_fallback, max_edge_sq,
			sensor_basis, base_cell_size, is_perspective, distances, fov_deg,
			collect_edges, faces, edges
		)
	elif gx >= 2 and gy >= 2:
		_build_per_vertex_triangles(
			gx, gy, points, normals, hits, ref_fallback, max_edge_sq,
			collect_edges, faces, edges
		)

	return { "faces": faces, "edges": edges }


static func _project_onto_plane(q: Vector3, p: Vector3, n: Vector3) -> Vector3:
	if n.length_squared() < 1e-6:
		return q
	return q - n * (q - p).dot(n)


static func _emit_triangle(
	a: Vector3,
	b: Vector3,
	c: Vector3,
	ref_normal: Vector3,
	max_edge_sq: float,
	faces: PackedVector3Array
) -> bool:
	if max_edge_sq > 0.0:
		if a.distance_squared_to(b) > max_edge_sq or b.distance_squared_to(c) > max_edge_sq or c.distance_squared_to(a) > max_edge_sq:
			return false
	# Godot/Jolt ConcavePolygonShape3D front face is CW viewed from outside:
	# outward normal is (c - a).cross(b - a).
	var outward := (c - a).cross(b - a)
	if outward.length_squared() <= 1e-12 * c.distance_squared_to(a) * b.distance_squared_to(a):
		return false
	if outward.dot(ref_normal) >= 0.0:
		faces.append(a)
		faces.append(b)
		faces.append(c)
	else:
		faces.append(a)
		faces.append(c)
		faces.append(b)
	return true


static func _avg_normal3(n0: Vector3, n1: Vector3, n2: Vector3, fallback: Vector3) -> Vector3:
	var s := n0 + n1 + n2
	return s.normalized() if s.length_squared() > 1e-6 else fallback


static func _avg_normal4(n0: Vector3, n1: Vector3, n2: Vector3, n3: Vector3, fallback: Vector3) -> Vector3:
	var s := n0 + n1 + n2 + n3
	return s.normalized() if s.length_squared() > 1e-6 else fallback


static func _build_per_vertex_triangles(
	gx: int,
	gy: int,
	points: PackedVector3Array,
	normals: PackedVector3Array,
	hits: PackedByteArray,
	fallback: Vector3,
	max_edge_sq: float,
	collect_edges: bool,
	faces: PackedVector3Array,
	edges: PackedVector3Array
) -> void:
	# Phong/Hermite normal-curved triangle blanket: subdivides each 2x2 ray cell into 4 symmetric
	# triangles meeting at a tangent-plane-projected center vertex -> watertight & high curvature accuracy.
	for y in gy - 1:
		var row0 := y * gx
		var row1 := (y + 1) * gx
		for x in gx - 1:
			var i00 := row0 + x
			var i10 := row0 + x + 1
			var i01 := row1 + x
			var i11 := row1 + x + 1

			var h00 := hits[i00] != 0
			var h10 := hits[i10] != 0
			var h01 := hits[i01] != 0
			var h11 := hits[i11] != 0
			var hit_sum := int(h00) + int(h10) + int(h01) + int(h11)
			if hit_sum < 3:
				continue

			var p00 := points[i00]
			var p10 := points[i10]
			var p01 := points[i01]
			var p11 := points[i11]

			var n00 := normals[i00]
			var n10 := normals[i10]
			var n01 := normals[i01]
			var n11 := normals[i11]

			if hit_sum == 4:
				var mid := (p00 + p10 + p01 + p11) * 0.25
				var proj_mid := (
					_project_onto_plane(mid, p00, n00)
					+ _project_onto_plane(mid, p10, n10)
					+ _project_onto_plane(mid, p01, n01)
					+ _project_onto_plane(mid, p11, n11)
				) * 0.25
				var center := mid.lerp(proj_mid, _PHONG_BLEND)
				var rn := _avg_normal4(n00, n10, n01, n11, fallback)

				var ok_t := _emit_triangle(p00, p10, center, rn, max_edge_sq, faces)
				var ok_r := _emit_triangle(p10, p11, center, rn, max_edge_sq, faces)
				var ok_b := _emit_triangle(p11, p01, center, rn, max_edge_sq, faces)
				var ok_l := _emit_triangle(p01, p00, center, rn, max_edge_sq, faces)

				if collect_edges:
					if ok_t:
						edges.append(p00); edges.append(p10)
					if ok_r:
						edges.append(p10); edges.append(p11)
					if ok_b:
						edges.append(p11); edges.append(p01)
					if ok_l:
						edges.append(p01); edges.append(p00)
					if ok_t or ok_l:
						edges.append(p00); edges.append(center)
					if ok_t or ok_r:
						edges.append(p10); edges.append(center)
					if ok_r or ok_b:
						edges.append(p11); edges.append(center)
					if ok_b or ok_l:
						edges.append(p01); edges.append(center)
			else:
				# Exactly 3 corners hit — emit the single valid corner triangle.
				var a: Vector3
				var b: Vector3
				var c: Vector3
				var rn: Vector3
				if not h00:
					a = p10; b = p11; c = p01; rn = _avg_normal3(n10, n11, n01, fallback)
				elif not h10:
					a = p00; b = p11; c = p01; rn = _avg_normal3(n00, n11, n01, fallback)
				elif not h01:
					a = p00; b = p10; c = p11; rn = _avg_normal3(n00, n10, n11, fallback)
				else:
					a = p00; b = p10; c = p01; rn = _avg_normal3(n00, n10, n01, fallback)
				if _emit_triangle(a, b, c, rn, max_edge_sq, faces) and collect_edges:
					edges.append(a); edges.append(b)
					edges.append(b); edges.append(c)
					edges.append(c); edges.append(a)


static func _build_per_face_squares(
	gx: int,
	gy: int,
	points: PackedVector3Array,
	normals: PackedVector3Array,
	hits: PackedByteArray,
	fallback: Vector3,
	max_edge_sq: float,
	sensor_basis: Basis,
	base_cell_size: float,
	is_perspective: bool,
	distances: PackedFloat32Array,
	fov_deg: float,
	collect_edges: bool,
	faces: PackedVector3Array,
	edges: PackedVector3Array
) -> void:
	# Single connected, watertight square-face blanket where every ray hit (x, y) is the center
	# of a square face whose height and orientation come from (P, N).
	var sensor_right := sensor_basis.x.normalized() if sensor_basis.x.length_squared() > 1e-6 else Vector3.RIGHT
	var sensor_up := sensor_basis.y.normalized() if sensor_basis.y.length_squared() > 1e-6 else Vector3.UP
	var ray_dir := (-sensor_basis.z).normalized() if sensor_basis.z.length_squared() > 1e-6 else -fallback
	var dominant_grid := float(maxi(gx, gy))
	var persp_cell_factor := (2.0 * tan(deg_to_rad(fov_deg * 0.5))) / dominant_grid if is_perspective else 0.0

	var cw := gx + 1
	var ch := gy + 1
	var corner_tangent_sum := PackedVector3Array()
	corner_tangent_sum.resize(cw * ch)
	corner_tangent_sum.fill(Vector3.ZERO)
	var corner_center_sum := PackedVector3Array()
	corner_center_sum.resize(cw * ch)
	corner_center_sum.fill(Vector3.ZERO)
	var corner_count := PackedInt32Array()
	corner_count.resize(cw * ch)
	corner_count.fill(0)

	# The corner offsets are constant across an orthographic grid.
	var half_size := base_cell_size * 0.5
	var right := sensor_right * half_size
	var up := sensor_up * half_size
	var d00 := -right + up
	var d10 := right + up
	var d11 := right - up
	var d01 := -right - up
	var unit_normals := PackedVector3Array()
	unit_normals.resize(gx * gy)

	# Pass 1: Project each hitting face's 4 corners onto its tangent plane (P, N)
	# and accumulate into the shared (gx+1) x (gy+1) corner grid.
	for y in gy:
		var row := y * gx
		for x in gx:
			var idx := row + x
			if hits[idx] == 0:
				continue
			var p := points[idx]
			var n := normals[idx]
			if n.length_squared() < 1e-6:
				n = fallback
			else:
				n = n.normalized()

			unit_normals[idx] = n
			var denom := ray_dir.dot(n)
			var safe_denom := denom if absf(denom) >= 0.3 else (-0.3 if denom <= 0.0 else 0.3)

			if is_perspective:
				half_size = base_cell_size * 0.5
				if idx < distances.size():
					# Convert radial distance to camera-axis depth for equal pixel spacing.
					var offset := Vector2(x + 0.5 - gx * 0.5, y + 0.5 - gy * 0.5) * persp_cell_factor
					half_size = distances[idx] * persp_cell_factor / sqrt(1.0 + offset.length_squared()) * 0.5
				right = sensor_right * half_size
				up = sensor_up * half_size
				d00 = -right + up
				d10 = right + up
				d11 = right - up
				d01 = -right - up

			var c00 := p + d00 - ray_dir * (d00.dot(n) / safe_denom)
			var c10 := p + d10 - ray_dir * (d10.dot(n) / safe_denom)
			var c11 := p + d11 - ray_dir * (d11.dot(n) / safe_denom)
			var c01 := p + d01 - ray_dir * (d01.dot(n) / safe_denom)

			var ci00 := y * cw + x
			var ci10 := y * cw + (x + 1)
			var ci11 := (y + 1) * cw + (x + 1)
			var ci01 := (y + 1) * cw + x

			corner_tangent_sum[ci00] += c00; corner_center_sum[ci00] += p; corner_count[ci00] += 1
			corner_tangent_sum[ci10] += c10; corner_center_sum[ci10] += p; corner_count[ci10] += 1
			corner_tangent_sum[ci11] += c11; corner_center_sum[ci11] += p; corner_count[ci11] += 1
			corner_tangent_sum[ci01] += c01; corner_center_sum[ci01] += p; corner_count[ci01] += 1

	# Finalize shared corner positions with 0.5 Hermite curvature blend on interior corners.
	for ci in cw * ch:
		var cnt := corner_count[ci]
		if cnt > 0:
			var inv := 1.0 / float(cnt)
			var t_avg := corner_tangent_sum[ci] * inv
			if cnt == 4:
				var c_avg := corner_center_sum[ci] * inv
				corner_tangent_sum[ci] = c_avg.lerp(t_avg, _PHONG_BLEND)
			else:
				corner_tangent_sum[ci] = t_avg

	# Pass 2: Emit each hitting square face fanned from exact center hit P to its 4 shared corners.
	for y in gy:
		var row := y * gx
		for x in gx:
			var idx := row + x
			if hits[idx] == 0:
				continue
			var p := points[idx]
			var n := unit_normals[idx]

			var v00 := corner_tangent_sum[y * cw + x]
			var v10 := corner_tangent_sum[y * cw + (x + 1)]
			var v11 := corner_tangent_sum[(y + 1) * cw + (x + 1)]
			var v01 := corner_tangent_sum[(y + 1) * cw + x]

			var ok0 := _emit_triangle(p, v00, v10, n, max_edge_sq, faces)
			var ok1 := _emit_triangle(p, v10, v11, n, max_edge_sq, faces)
			var ok2 := _emit_triangle(p, v11, v01, n, max_edge_sq, faces)
			var ok3 := _emit_triangle(p, v01, v00, n, max_edge_sq, faces)

			if collect_edges:
				if ok0:
					edges.append(v00); edges.append(v10)
				if ok1:
					edges.append(v10); edges.append(v11)
				if ok2:
					edges.append(v11); edges.append(v01)
				if ok3:
					edges.append(v01); edges.append(v00)
