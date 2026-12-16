extends SceneTree
## Fixed-workload benchmark. Run with a display and --disable-vsync.
## Timings cover individual operations. They are not whole-game frame times.

const ITERATIONS := 30


func _initialize() -> void:
	if DisplayServer.get_name() == "headless":
		printerr("This benchmark requires a renderer.")
		quit(1)
		return
	create_timer(60.0).timeout.connect(func(): quit(2))
	run.call_deferred()


func report(label: String, start: int) -> void:
	var mean_ms := (Time.get_ticks_usec() - start) / (1000.0 * ITERATIONS)
	print("%s  %.3f ms" % [label, mean_ms])


func run() -> void:
	var plane := MeshInstance3D.new()
	var mesh := PlaneMesh.new()
	mesh.size = Vector2(12, 12)
	plane.mesh = mesh
	plane.rotation.x = 0.07
	root.add_child(plane)

	var sensor := ProximitySensor.new()
	sensor.enabled = false
	sensor.position = Vector3.UP * 2
	sensor.target_position = Vector3.DOWN * 5
	sensor.grid_size = Vector2i(64, 64)
	sensor.Visualize = ProximitySensor.VISUALIZE_ALWAYS
	root.add_child(sensor)
	await process_frame
	await sensor.cast()
	if sensor.get_hit_fraction() != 1.0:
		printerr("Expected a full grid of hits on the benchmark plane.")
		quit(1)
		return

	# Isolate CPU preparation from rendering and physics.
	var start := Time.get_ticks_usec()
	for i in ITERATIONS:
		sensor._update_visualization()
	report("Unchanged debug meshes", start)
	start = Time.get_ticks_usec()
	for i in ITERATIONS:
		sensor.collision_points.fill(Vector3(i, 2, 3))
		sensor._update_visualization()
	report("All debug pointers moving", start)

	sensor.Visualize = ProximitySensor.VISUALIZE_DISABLED
	sensor.generate_collision_blanket = true
	sensor.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_FACE
	sensor.projection_mode = ProximitySensor.ProjectionMode.PERSPECTIVE
	await sensor.cast()
	await physics_frame
	await physics_frame
	start = Time.get_ticks_usec()
	for i in ITERATIONS:
		sensor._apply_collision_blanket_update()
	report("Unchanged per-face blanket", start)

	# Include the wait for each real viewport render and readback.
	sensor.generate_collision_blanket = false
	await sensor.cast()
	for moving in [false, true]:
		start = Time.get_ticks_usec()
		for i in ITERATIONS:
			if moving:
				sensor.position.x += 0.01
			await sensor.cast()
		report("Moving cast" if moving else "Stationary cast", start)
	quit()
