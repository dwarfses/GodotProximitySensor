extends SceneTree

var failures := 0

func check(ok: bool, description: String) -> void:
	if not ok:
		failures += 1
		printerr("FAIL ", description)


func _initialize() -> void:
	create_timer(15.0).timeout.connect(_timeout)
	run.call_deferred()


func _timeout() -> void:
	printerr("FAIL sensor capture timed out")
	quit(1)


func run() -> void:
	var sensor := ProximitySensor.new()
	sensor.enabled = false
	sensor.grid_size = Vector2i(0, 100)
	check(sensor.grid_size == Vector2i(1, 64), "grid limits")
	sensor.grid_size = Vector2i(3, 1)
	sensor.generate_collision_blanket = true
	root.add_child(sensor)

	# Feed the same packed data layout as a GPU readback, including a partial hit word.
	var layout := ProximitySensorCompositorEffect._compute_buffer_layout(sensor.grid_size, true, false, true)
	sensor._request_id += 1
	layout.stamp = {
		"id": sensor._request_id, "frame": Engine.get_process_frames(),
		"usec": Time.get_ticks_usec(), "origin": sensor.position,
		"blanket_mode": sensor.collision_blanket_mode,
		"edge_length": sensor.collision_blanket_max_edge_length,
	}
	var data := PackedByteArray()
	data.resize(layout.total_bytes)
	data.encode_u32(0, 1)
	data.encode_float(layout.off_faces * 4 + 12, 1.0)
	data.encode_float(layout.off_faces * 4 + 32, 1.0)
	data.encode_float(layout.off_dist * 4 + 4, 0.5)
	data[layout.off_hits * 4 + 1] = 1
	sensor._on_rd_readback(data, sensor.grid_size, layout)
	check(sensor.last_is_colliding and sensor.last_distance == 0.5, "center readback")
	check(sensor.get_closest_hit_index() == 1, "nearest hit")
	sensor._on_rd_readback(data, Vector2i.ONE, layout)
	check(sensor.last_is_colliding, "discard duplicate readback")
	sensor.grid_size = Vector2i.ONE
	check(not sensor.last_is_colliding and sensor.last_distance == 0.0, "resize clears center")
	check(not sensor._has_pending_gpu_blanket, "resize discards obsolete triangles")

	sensor.target_position = Vector3.ZERO
	sensor.position = Vector3.RIGHT
	var snapshot := await sensor.cast_all()
	sensor.position = Vector3.UP
	await sensor.cast()
	check(snapshot.points[0] == Vector3.RIGHT, "previous snapshot survives next cast")
	snapshot.hits[0] = 1
	check(sensor.collision_hits[0] == 0, "snapshot edits are isolated")
	sensor._on_rd_readback(data, Vector2i(3, 1), layout)
	check(sensor.collision_hits.size() == 1, "late readback ignored")
	sensor.target_position = Vector3.DOWN
	await sensor.cast()
	check(not sensor.last_is_colliding, "empty scene returns a miss")
	if DisplayServer.get_name() != "headless":
		await check_rendered_plane(sensor)
	sensor.queue_free()

	var points := PackedVector3Array([Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector3.RIGHT + Vector3.BACK])
	var normals := PackedVector3Array([Vector3.UP, Vector3.UP, Vector3.UP, Vector3.UP])
	var hits := PackedByteArray([1, 1, 1, 1])
	var blanket := ProximitySensorCollisionBlanket
	var mesh := blanket.build(Vector2i(2, 2), points, normals, hits, Vector3.UP)
	check(mesh.faces.size() == 12, "four triangles per cell")
	for i in range(0, mesh.faces.size(), 3):
		var a: Vector3 = mesh.faces[i]
		var b: Vector3 = mesh.faces[i + 1]
		var c: Vector3 = mesh.faces[i + 2]
		check((c - a).cross(b - a).y > 0, "front face points up")
	mesh = blanket.build(Vector2i(2, 2), points, normals, hits, Vector3.UP, blanket.Mode.PER_VERTEX, 0.1)
	check(mesh.faces.is_empty(), "edge cutoff")
	mesh = blanket.build(Vector2i.ONE, points, normals, hits, Vector3.UP, blanket.Mode.PER_FACE, 0.0, false, Basis(Vector3.RIGHT, -PI / 2))
	check(mesh.faces.size() == 12, "single ray square")
	mesh = blanket.build(Vector2i.ONE, points, PackedVector3Array(), hits, Vector3.UP, blanket.Mode.PER_FACE)
	check(mesh.faces.is_empty(), "incomplete normals rejected")
	print("Sensor test failures = ", failures)
	quit(int(failures > 0))


func check_rendered_plane(sensor: ProximitySensor) -> void:
	var plane := MeshInstance3D.new()
	var surface := PlaneMesh.new()
	surface.size = Vector2(10, 10)
	plane.mesh = surface
	root.add_child(plane)
	sensor.grid_size = Vector2i(3, 3)
	sensor.target_position = Vector3.DOWN * 2.0
	await RenderingServer.frame_post_draw
	for mode in [ProximitySensor.ProjectionMode.ORTHOGONAL, ProximitySensor.ProjectionMode.PERSPECTIVE]:
		sensor.projection_mode = mode
		var grid := await sensor.cast_all()
		check(grid.hits.count(1) == 9, "all nine rays hit plane")
		check(absf(sensor.last_distance - 1.0) < 0.01, "plane one meter below sensor")
		check(sensor.last_collision_normal.dot(Vector3.UP) > 0.98, "plane normal")
	await check_repeated_samples(sensor)
	plane.free()


func check_repeated_samples(sensor: ProximitySensor) -> void:
	# A partial 8x8 workgroup on both axes exercises the shared corner borders.
	sensor.grid_size = Vector2i(9, 13)
	sensor.projection_mode = ProximitySensor.ProjectionMode.ORTHOGONAL
	sensor.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_FACE
	sensor.Visualize = ProximitySensor.VISUALIZE_ALWAYS
	var sample := await sensor.cast_all()
	var index := sensor.get_center_ray_index()
	var hit_point: Vector3 = sample.points[index]
	var before := sensor._vis_hit_spheres_mmi.multimesh.get_instance_transform(index)
	sensor.collision_points[index] += Vector3.UP
	sensor.collision_hits[0] = 0
	sensor._update_visualization()
	var moved := sensor._vis_hit_spheres_mmi.multimesh.get_instance_transform(index)
	check(moved != before, "single changed hit moves the debug pointer")
	await sensor.cast()
	check(sensor.get_sample_id() > sample.sample_id, "identical capture advances sample id")
	check(sensor.collision_hits[0] == 1 and sensor.collision_points[index] == hit_point,
		"fresh capture restores edited public arrays")
	check(sensor._vis_hit_spheres_mmi.multimesh.get_instance_transform(index) == before,
		"fresh capture restores the debug pointer")
	for i in 3:
		await physics_frame
	var faces := sensor.get_collision_blanket_faces()
	check(faces.size() == 12 * sensor.get_ray_count(), "partial workgroups emit all triangles")
	var corners := {}
	for i in range(0, faces.size(), 3):
		corners[faces[i + 1]] = true
		corners[faces[i + 2]] = true
	check(corners.size() == 10 * 14, "adjacent tiles share exact corners across workgroups")
	sensor.collision_blanket_max_edge_length = 0.001
	for i in 3:
		await physics_frame
	check(sensor.get_collision_blanket_faces().is_empty(), "new edge cutoff invalidates cached faces")
	sensor.collision_blanket_max_edge_length = 0.0
	sensor.Visualize = ProximitySensor.VISUALIZE_DISABLED
	for i in 3:
		await physics_frame
	check(sensor.get_collision_blanket_faces().size() == faces.size(), "rebuild after restoring cutoff")
