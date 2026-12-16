extends Node3D
## Run this scene with a real renderer. See README for the optional arguments.

var passed := 0
var failed := 0
var renderer: String
var stage := "init"
var variant := ""


func check(ok: bool, test_name: String, detail: String) -> void:
	if ok:
		passed += 1
	else:
		failed += 1
	print("LAB ", "PASS " if ok else "FAIL ", test_name, " ", detail)


func _ready() -> void:
	renderer = RenderingServer.get_current_rendering_method()
	if "--native" in OS.get_cmdline_user_args():
		variant = "_native"
	if "--half-scale" in OS.get_cmdline_user_args():
		get_viewport().scaling_3d_scale = 0.5
		variant = "_half"
	if "--slow" in OS.get_cmdline_user_args():
		variant = "_slow"
	print("LAB START ", renderer, " ", RenderingServer.get_current_rendering_driver_name(),
		" viewport=", get_viewport().size, " scale=", get_viewport().scaling_3d_scale)
	get_tree().create_timer(60.0).timeout.connect(func():
		print("LAB TIMEOUT ", stage)
		get_tree().quit(2))
	await get_tree().process_frame
	await plane_checks()
	await demo_checks()
	print("LAB END ", renderer, " passed=", passed, " failed=", failed)
	get_tree().quit(1 if failed else 0)


func plane_checks() -> void:
	stage = "plane"
	var plane := MeshInstance3D.new()
	var mesh := PlaneMesh.new()
	mesh.size = Vector2(12, 12)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color(0.8, 0.4, 0.2)
	mesh.material = mat
	plane.mesh = mesh
	add_child(plane)
	var s := ProximitySensor.new()
	s.enabled = false
	s.position = Vector3(0, 2, 0)
	s.target_position = Vector3(0, -4, 0)
	add_child(s)
	await get_tree().process_frame
	var hit := await s.cast()
	check(s.last_is_colliding and absf(hit[3] - 2.0) < 0.02 and hit[0].length() < 0.05,
		"manual 2m hit", str(hit))
	check(hit[1].dot(Vector3.UP) > 0.98, "up normal", str(hit[1]))
	var c: Color = hit[2]
	check(absf(c.r - 0.8) < 0.05 and absf(c.g - 0.4) < 0.05 and absf(c.b - 0.2) < 0.05,
		"albedo", str(c))
	check(not s.is_colliding() and s.get_collision_point() == null, "disabled getters", str(s.enabled))
	stage = "layer mask"
	s.cull_mask = 2
	await s.cast()
	check(not s.last_is_colliding, "excluded layer", str(s.last_is_colliding))
	s.cull_mask = 1
	s.target_position = Vector3.DOWN
	await s.cast()
	check(not s.last_is_colliding, "out of range", str(s.last_is_colliding))
	s.target_position = Vector3(0, -4, 0)
	for side in [8, 64]:
		stage = "grid " + str(side)
		s.grid_size = Vector2i(side, side)
		var grid := await s.cast_all()
		var hits: int = grid.hits.count(1)
		var valid := 0
		for i in grid.hits.size():
			if absf(grid.distances[i] - 2.0) < 0.02 and absf(grid.points[i].y) < 0.02 and grid.normals[i].y > 0.98:
				valid += 1
		check(hits == side * side and valid == hits, stage, "hits=%d valid=%d" % [hits, valid])
	stage = "perspective"
	s.grid_size = Vector2i(9, 1)
	s.projection_mode = ProximitySensor.ProjectionMode.PERSPECTIVE
	var fan := await s.cast_all()
	check(fan.hits.count(1) == 9 and absf(fan.distances[4] - 2.0) < 0.03 and fan.distances[0] > 2.1 and fan.distances[8] > 2.1, stage, str(fan.distances))
	stage = "snapshot"
	var copy := s.get_snapshot()
	copy.hits[4] = 0
	copy.points[4] = Vector3.ONE
	check(s.get_hit().index == 4 and s.get_hit().point.length() < 0.05 and s.get_hit_fraction() == 1.0,
		"independent snapshot", str(s.get_hit()))
	check(s.get_hit_at(4, 0).cell == Vector2i(4, 0) and s.get_hit_at(-1, 0).is_empty()
		and s.get_hit_at(9, 0).is_empty() and s.get_hit(-2).is_empty() and s.get_hit(9).is_empty(),
		"cell bounds", str(s.get_center_ray_index()))
	check(s.get_hit_indices(2.03) == PackedInt32Array([3, 4, 5]) and s.get_closest_hit().index == 4,
		"distance filter", str(s.get_hit_indices(2.03)))
	check(fan.sample_id > 0 and fan.capture_usec > 0 and fan.origin == s.position and fan.latency_ms >= 0
		and s.get_sample_age_ms() >= fan.latency_ms and fan.latency_frames >= 0,
		"timing", "%s frames / %.2f ms" % [fan.latency_frames, fan.latency_ms])
	var events: Array[String] = []
	s.hit_started.connect(func(): events.append("start"))
	s.hit_ended.connect(func(): events.append("end"))
	s.target_position = Vector3.ZERO
	await s.cast()
	check(s.get_hit().is_empty() and s.get_closest_hit().is_empty() and s.get_hit_fraction() == 0,
		"empty capture", str(s.get_sample_id()))
	s.target_position = Vector3.DOWN * 4
	await s.cast()
	await s.cast()
	check(events == ["end","start"], "center transitions", str(events))
	s.grid_size = Vector2i.ONE
	check(s.get_sample_id() == 0 and s.get_latency_frames() == -1 and s.get_sample_origin() == null
		and s.get_sample_age_ms() < 0 and s.get_hit().is_empty(), "resize invalidation", str(s.get_sample_id()))
	s.projection_mode = ProximitySensor.ProjectionMode.ORTHOGONAL
	stage = "in-flight movement"
	s.enabled = true
	var measurements := {"count":0,"bad":0,"id":0}
	var record := func() -> void:
		if (s.get_sample_id() <= measurements.id or not s.last_is_colliding
				or absf(s.last_collision_point.x - s.get_sample_origin().x) > 0.02):
			measurements.bad += 1
		measurements.id = s.get_sample_id()
		measurements.count += 1
	s.grid_updated.connect(record)
	for i in 16:
		s.position.x = i * 0.1
		await get_tree().process_frame
	s.position.x = -2.0
	var fresh := await s.cast_all()
	s.grid_updated.disconnect(record)
	check(absf(fresh.points[0].x + 2.0) < 0.02 and fresh.origin == s.position, "fresh manual cast", str(fresh.points[0]))
	check(measurements.bad == 0 and measurements.count >= 10, "moving captures", str(measurements))
	s.enabled = false
	s.async_readback = false
	s.position.x = 1.25
	var sync := await s.cast_all()
	check(sync.sample_id > fresh.sample_id and absf(sync.points[0].x - 1.25) < 0.02, "sync readback", str(sync.points[0]))
	stage = "manual blanket"
	s.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_FACE
	s.generate_collision_blanket = true
	await s.cast()
	for i in 3:
		await get_tree().physics_frame
	var ground := s.intersect_blanket(s.position, s.position + Vector3.DOWN * 4)
	check(not ground.is_empty() and absf(ground.position.y) < 0.02, "manual blanket", str(ground.get("position")))
	s.target_position = Vector3.ZERO
	await s.cast()
	for i in 3:
		await get_tree().physics_frame
	check(s.get_collision_blanket_faces().is_empty() and s.get_collision_blanket_shape().get_faces().is_empty(),
		"clear stale blanket", str(s.get_collision_blanket_faces().size()))
	s.queue_free()
	await get_tree().process_frame
	await geometry_checks()
	stage = "sloping plane"
	plane.rotation.x = 0.3
	var tilted := ProximitySensor.new()
	tilted.enabled = false
	tilted.position = Vector3.UP * 2
	tilted.target_position = Vector3.DOWN * 4
	tilted.grid_size = Vector2i(3, 5)
	add_child(tilted)
	await tilted.cast()
	var expected := plane.global_basis.y
	var good := 0
	for i in tilted.get_hit_indices():
		if tilted.collision_normals[i].dot(expected) > 0.998 and absf(expected.dot(tilted.collision_points[i])) < 0.005:
			good += 1
	check(good == 15, "sloping plane normals and positions", str(good))
	tilted.queue_free()
	plane.queue_free()
	await get_tree().process_frame
	await get_tree().process_frame


func geometry_checks() -> void:
	stage = "two sensors"
	var a := ProximitySensor.new()
	var b := ProximitySensor.new()
	for sensor in [a, b]:
		sensor.enabled = false
		sensor.position = Vector3.UP * 2
		sensor.target_position = Vector3.DOWN * (4 if sensor == a else 10)
		add_child(sensor)
	await a.cast()
	await b.cast()
	check(absf(a.last_distance - 2.0) < 0.01 and absf(b.last_distance - 2.0) < 0.01,
		"same grid, different ranges", str([a.last_distance, b.last_distance]))
	# Change settings before the viewport draws, without requesting a second cast.
	a.cast()
	a.target_position = Vector3.UP
	a.cull_mask = 2
	await a.grid_updated
	check(a.last_is_colliding and absf(a.last_distance - 2.0) < 0.01,
		"pending capture retains pose and layer mask", str(a.last_distance))
	await a.cast()
	check(not a.last_is_colliding, "next capture uses new settings", str(a.last_distance))
	a.target_position = Vector3.DOWN * 4
	a.cull_mask = 1
	b.queue_free()
	await get_tree().process_frame

	stage = "projection footprint"
	a.grid_size = Vector2i(3, 1)
	a.projection_mode = ProximitySensor.ProjectionMode.PERSPECTIVE
	a.fov = 90.0
	a.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_FACE
	a.generate_collision_blanket = true
	await a.cast()
	for i in 3:
		await get_tree().physics_frame
	# A 90-degree fan at 2 m spans exactly 4 m across a plane.
	var half_width := 0.0
	for vertex in a.get_collision_blanket_faces():
		half_width = maxf(half_width, absf(vertex.z))
	check(absf(half_width - 2.0) < 0.01, "perspective half width", str(half_width))
	a.grid_size = Vector2i.ONE
	a.projection_mode = ProximitySensor.ProjectionMode.ORTHOGONAL
	a.sensor_size = 0.01
	await a.cast()
	# Changing the next capture must not resize the previous sample's faces.
	a.sensor_size = 1.0
	for i in 3:
		await get_tree().physics_frame
	var radius := 0.0
	for vertex in a.get_collision_blanket_faces():
		radius = maxf(radius, absf(vertex.z))
	check(absf(radius - 0.005) < 0.0001, "small ortho half width", str(radius))
	a.cull_mask = 0
	await a.cast()
	check(not a.last_is_colliding and a.get_hit().is_empty(), "empty layer mask", str(a.last_distance))
	a.cull_mask = 1
	a.grid_size = Vector2i(3, 2)
	a.sensor_size = 3.0
	a.Visualize = ProximitySensor.VISUALIZE_ALWAYS
	for mode in [ProximitySensor.CollisionBlanketMode.PER_VERTEX, ProximitySensor.CollisionBlanketMode.PER_FACE]:
		a.collision_blanket_mode = mode
		await a.cast()
		for i in 3:
			await get_tree().physics_frame
		var expected := 8 if mode == ProximitySensor.CollisionBlanketMode.PER_VERTEX else 24
		var count := a.get_collision_blanket_faces().size() / 3
		check(count == expected, "rectangular wireframe mode %d" % mode, str(count))
	a.collision_blanket_max_edge_length = 0.1
	await a.cast()
	for i in 3:
		await get_tree().physics_frame
	check(a.get_collision_blanket_faces().is_empty(), "edge limit", str(a.get_collision_blanket_faces().size()))
	a.queue_free()
	await get_tree().process_frame


func snapshot(label: String) -> void:
	if not "--screenshots" in OS.get_cmdline_user_args():
		return
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var err := img.save_png(ProjectSettings.globalize_path("res://") + renderer + variant + "_" + label + ".png")
	if err != OK:
		print("LAB screenshot error ", err)


func demo_checks() -> void:
	stage = "terrain demo"
	var scene := (load("res://demo/terrain_demo.tscn") as PackedScene).instantiate()
	add_child(scene)
	var s: ProximitySensor = scene.get_node("ProximitySensor")
	for i in 10:
		await s.grid_updated
	var initial := s.collision_points.duplicate()
	await get_tree().create_timer(0.65).timeout
	await s.grid_updated
	# The shader clamps water to a fixed height, so sample the entire patch.
	var changed := 0
	var peak := 0.0
	for i in initial.size():
		var shift := absf(initial[i].y - s.collision_points[i].y)
		if shift > 0.005:
			changed += 1
		peak = maxf(peak, shift)
	check(s.get_hit_count() == 64 and s.is_colliding() and changed >= 8, stage,
		"hits=%d changed=%d max_delta_y=%.5f" % [s.get_hit_count(), changed, peak])
	await snapshot("terrain")
	scene.queue_free()
	await get_tree().process_frame
	await get_tree().process_frame
	if variant == "_slow":
		Engine.max_fps = 4
		print("LAB cap ball demo at 4 FPS")
	# Start from the same spawn point for each mode. Avoid carrying a fall into the next test.
	for mode in [ProximitySensor.CollisionBlanketMode.PER_FACE, ProximitySensor.CollisionBlanketMode.PER_VERTEX]:
		stage = "ball " + ("per face" if mode == ProximitySensor.CollisionBlanketMode.PER_FACE else "per vertex")
		scene = (load("res://demo/endless_ball_demo.tscn") as PackedScene).instantiate()
		s = scene.get_node("ProximitySensor")
		s.collision_blanket_mode = mode
		if "--native" in OS.get_cmdline_user_args():
			scene.set("android_forward_plus_scale", 1.0)
		add_child(scene)
		print("LAB DEMO scale=", get_viewport().scaling_3d_scale,
			" shadows=", scene.get_node("DirectionalLight3D").shadow_enabled)
		var ball: RigidBody3D = scene.get_node("Ball")
		var lost := 0
		var start := Time.get_ticks_msec()
		var frames := Engine.get_process_frames()
		var samples := PackedFloat32Array()
		var elapsed := 0.0
		while elapsed < 1.3:
			await get_tree().physics_frame
			elapsed += get_physics_process_delta_time()
			if elapsed > 0.75:
				var pos := ball.global_position
				var surface := s.intersect_blanket(pos + Vector3.UP * 2, pos + Vector3.DOWN * 2, [ball.get_rid()])
				if surface.get("collider") == s.get_collision_blanket_body():
					samples.append(pos.y - surface.position.y)
				else:
					lost += 1
		var seconds := (Time.get_ticks_msec() - start)/1000.0
		var fps := (Engine.get_process_frames() - frames) / seconds
		var gaps := Array(samples)
		print("LAB STATS ", stage, " seconds=%.2f fps=%.1f min_gap=%s max_gap=%s" % [
			seconds, fps, gaps.min(), gaps.max()])
		var faces := s.get_collision_blanket_faces()
		var gap := ball.global_position.y - s.last_collision_point.y
		print("LAB DELIVERY ", stage, " latency=", s.get_latency_ms(),
			" frames=", s.get_latency_frames(), " missing_ground=", lost)
		# The ball can roll downhill. Test its clearance over time instead of vertical speed.
		var supported: bool = samples.size() >= 3 and lost == 0 and gaps.min() > 0.18 and gaps.max() < 0.42
		check(not ball.freeze and s.get_hit_count() == s.get_ray_count()
			and faces.size() >= 3 and supported, stage,
			"hits=%d triangles=%d center_delta=%.4f vy=%.4f frozen=%s" % [s.get_hit_count(), faces.size()/3, gap, ball.linear_velocity.y, ball.freeze])
		if mode == ProximitySensor.CollisionBlanketMode.PER_FACE:
			await snapshot("ball")
			var key := InputEventKey.new()
			key.keycode = KEY_SPACE
			key.pressed = true
			scene.call("_unhandled_input", key)
			await get_tree().physics_frame
			await get_tree().physics_frame
			check(ball.linear_velocity.y > 2.0, "grounded jump", str(ball.linear_velocity.y))
		scene.queue_free()
		await get_tree().process_frame
		await get_tree().process_frame
