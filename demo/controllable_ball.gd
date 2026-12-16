extends Node3D
## Endless stationary GPU-terrain rolling ball demo.
## - EndlessTerrain mesh snaps by exact vertex spacing around the ball (stationary world-space noise).
## - ProximitySensor floats upright above the ball, generating a live post-physics Collision Blanket.
## - Keyboard controls: WASD / Arrows to roll, Space to jump, 1/2 or M to switch
##   Per Vertex (Triangle) / Per Face (Square), V to toggle rays, C to toggle blanket wireframe, R to reset.

@export var move_force: float = 22.0
@export var max_horizontal_speed: float = 10.0
@export var jump_impulse: float = 5.5
@export var sensor_height_offset: float = 2.6
@export var camera_offset: Vector3 = Vector3(0.0, 3.6, 5.8)
@export var camera_follow_speed: float = 6.0
## Demo-only pixel budget. Set to 1.0 to keep the project's resolution and shadows.
@export_range(0.25, 1.0, 0.05) var android_forward_plus_scale: float = 0.5

@onready var ball: RigidBody3D = $Ball
@onready var sensor: ProximitySensor = $ProximitySensor
@onready var terrain_mesh: MeshInstance3D = $EndlessTerrain
@onready var camera: Camera3D = $Camera3D
@onready var hud_label: Label = $HUD/Panel/Margin/VBox/InfoLabel
@onready var color_swatch: ColorRect = $HUD/Panel/Margin/VBox/ColorRow/ColorSwatch

var _terrain_snap_step: float = 0.25
var _mesh_ready: bool = false
var _jump_requested := false
var _spawn_pos: Vector3
var _original_scale := -1.0
var _original_shadows := false
var _hud_elapsed := 0.0
var _renderer_name: String


func _ready() -> void:
	_renderer_name = RenderingServer.get_current_rendering_method()
	if (OS.has_feature("android") and _renderer_name == "forward_plus"
			and android_forward_plus_scale < 1.0):
		# Only the demo camera needs fewer pixels. Sensor grid resolution is independent.
		_original_scale = get_viewport().scaling_3d_scale
		get_viewport().scaling_3d_scale = minf(_original_scale, android_forward_plus_scale)
		_original_shadows = $DirectionalLight3D.shadow_enabled
		$DirectionalLight3D.shadow_enabled = false
	_spawn_pos = ball.global_position
	# Compute exact vertex grid step so snapping the terrain plane never causes vertex swimming.
	var pm := terrain_mesh.mesh as PlaneMesh
	if pm != null and pm.subdivide_width > 0:
		_terrain_snap_step = pm.size.x / float(pm.subdivide_width + 1)

	ball.can_sleep = false
	_sync_sensor_and_terrain()
	if sensor.generate_collision_blanket:
		# Freeze ball briefly until the first GPU Collision Blanket frame arrives.
		ball.freeze = true
		sensor.collision_blanket_updated.connect(_on_first_collision_blanket, CONNECT_ONE_SHOT)
	else:
		# No Collision Blanket enabled — let physics act on the ball immediately.
		ball.freeze = false
		_mesh_ready = true
	_update_hud()


func _exit_tree() -> void:
	if _original_scale > 0.0:
		get_viewport().scaling_3d_scale = _original_scale
		$DirectionalLight3D.shadow_enabled = _original_shadows
		_original_scale = -1.0


func _on_first_collision_blanket(faces: PackedVector3Array) -> void:
	if faces.size() >= 3 and not _mesh_ready:
		_mesh_ready = true
		# Place ball cleanly just above the detected surface underneath.
		if sensor.last_is_colliding:
			ball.global_position = sensor.last_collision_point + Vector3(0.0, 0.55, 0.0)
		ball.freeze = false
	elif not _mesh_ready:
		sensor.collision_blanket_updated.connect(_on_first_collision_blanket, CONNECT_ONE_SHOT)


func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.pressed or event.echo:
		return
	var key := event as InputEventKey
	match key.keycode:
		KEY_1:
			sensor.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_VERTEX
		KEY_2:
			sensor.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_FACE
		KEY_M:
			sensor.collision_blanket_mode = (
				ProximitySensor.CollisionBlanketMode.PER_FACE
				if sensor.collision_blanket_mode == ProximitySensor.CollisionBlanketMode.PER_VERTEX
				else ProximitySensor.CollisionBlanketMode.PER_VERTEX
			)
		KEY_V:
			sensor.Visualize = (
				ProximitySensor.VISUALIZE_DISABLED
				if sensor.Visualize != ProximitySensor.VISUALIZE_DISABLED
				else ProximitySensor.VISUALIZE_ALWAYS
			)
		KEY_C:
			sensor.show_collision_blanket = not sensor.show_collision_blanket
		KEY_R:
			_reset_ball()
		KEY_SPACE:
			_jump_requested = _mesh_ready


func _reset_ball() -> void:
	_jump_requested = false
	ball.linear_velocity = Vector3.ZERO
	ball.angular_velocity = Vector3.ZERO
	var ground_y := sensor.last_collision_point.y if sensor.last_is_colliding else _spawn_pos.y
	ball.global_position = Vector3(ball.global_position.x, ground_y + 1.2, ball.global_position.z)


func _physics_process(_delta: float) -> void:
	_sync_sensor_and_terrain()

	if not _mesh_ready:
		if not sensor.generate_collision_blanket:
			_mesh_ready = true
			ball.freeze = false
		else:
			return

	# Respawn above terrain if the ball ever somehow escapes below.
	if sensor.last_is_colliding and ball.global_position.y < sensor.last_collision_point.y - 3.0:
		_reset_ball()
		return

	# A delayed center ray can be over a different hill. Test the actual
	# physics surface beneath the ball before allowing a jump.
	if _jump_requested:
		_jump_requested = false
		var pos := ball.global_position
		var ground := sensor.intersect_blanket(pos, pos + Vector3.DOWN * 0.40, [ball.get_rid()])
		if not ground.is_empty() and ball.linear_velocity.y < 1.0:
			ball.apply_central_impulse(Vector3.UP * jump_impulse)

	# Keyboard WASD + Arrow keys movement.
	var input_dir := Vector2.ZERO
	if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP):
		input_dir.y -= 1.0
	if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN):
		input_dir.y += 1.0
	if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT):
		input_dir.x -= 1.0
	if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT):
		input_dir.x += 1.0

	if input_dir.length_squared() > 0.0:
		input_dir = input_dir.normalized()
		# Move relative to camera horizontal facing.
		var cam_fwd := -camera.global_basis.z
		cam_fwd.y = 0.0
		cam_fwd = cam_fwd.normalized() if cam_fwd.length_squared() > 1e-4 else Vector3.FORWARD
		var cam_right := camera.global_basis.x
		cam_right.y = 0.0
		cam_right = cam_right.normalized() if cam_right.length_squared() > 1e-4 else Vector3.RIGHT

		var wish_dir := (cam_right * input_dir.x - cam_fwd * input_dir.y).normalized()
		var horiz_vel := Vector3(ball.linear_velocity.x, 0.0, ball.linear_velocity.z)
		if horiz_vel.length() < max_horizontal_speed or horiz_vel.dot(wish_dir) < 0.0:
			ball.apply_central_force(wish_dir * move_force)
			# Also apply matching rolling torque so the ball visually rolls with grip.
			ball.apply_torque(Vector3.UP.cross(wish_dir) * (move_force * 0.35))


func _process(delta: float) -> void:
	var target_cam_pos := ball.global_position + camera_offset
	camera.global_position = camera.global_position.lerp(target_cam_pos, clampf(camera_follow_speed * delta, 0.0, 1.0))
	camera.look_at(ball.global_position + Vector3(0.0, 0.25, 0.0), Vector3.UP)
	_hud_elapsed += delta
	if _hud_elapsed >= 0.1:
		_hud_elapsed = fmod(_hud_elapsed, 0.1)
		_update_hud()


func _sync_sensor_and_terrain() -> void:
	var bpos := ball.global_position
	# Keep ProximitySensor upright above the ball (position-only follow, never tumbles with ball).
	sensor.global_position = Vector3(bpos.x, bpos.y + sensor_height_offset, bpos.z)
	sensor.global_rotation = Vector3.ZERO

	# Snap EndlessTerrain plane to exact vertex spacing so hills stay 100% stationary in world space.
	var snap_x := snappedf(bpos.x, _terrain_snap_step)
	var snap_z := snappedf(bpos.z, _terrain_snap_step)
	terrain_mesh.global_position = Vector3(snap_x, 0.0, snap_z)


func _update_hud() -> void:
	if hud_label == null:
		return
	var mode_label := (
		"PER_VERTEX (Triangle)"
		if sensor.collision_blanket_mode == ProximitySensor.CollisionBlanketMode.PER_VERTEX
		else "PER_FACE (Square)"
	)
	var tris := sensor.get_collision_blanket_faces().size() / 3
	var blanket_status := "%s (%d tris)" % [mode_label, tris] if sensor.generate_collision_blanket else "OFF"
	var speed := ball.linear_velocity.length()
	var delay := "waiting"
	if sensor.get_sample_id() > 0:
		delay = "%.1f ms (%d frames)" % [sensor.get_latency_ms(), sensor.get_latency_frames()]
	hud_label.text = (
		"WASD / Arrows: Roll  |  Space: Jump  |  R: Reset\n"
		+ "1: Per Vertex (Triangle)  |  2: Per Face (Square)  |  V: Rays  |  C: Blanket\n"
		+ "Collision Blanket: %s  |  Speed: %.1f m/s\n"
		+ "%s  |  %d FPS  |  %d/%d hits  |  Sample delay: %s"
	) % [blanket_status, speed, _renderer_name, Engine.get_frames_per_second(),
		sensor.get_hit_count(), sensor.get_ray_count(), delay]

	if color_swatch != null and sensor.last_is_colliding:
		color_swatch.color = sensor.last_collision_color
