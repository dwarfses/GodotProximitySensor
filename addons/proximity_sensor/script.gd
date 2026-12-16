@tool
@icon("icon.svg")
class_name ProximitySensor
extends Node3D
## GPU-based 3D proximity/ray sensor that estimates collision point, surface normal,
## and surface color from rendered geometry (including vertex-displaced shaders).
##
## Supports single-ray (1x1) and tiled multi-ray grids (WxH, orthogonal or perspective)
## from a single camera/SubViewport in one GPU render pass. Uses a
## RenderingDevice compute CompositorEffect with async readback on Forward+ and
## Forward Mobile, with an automatic Compatibility (OpenGL) fallback.

signal collision_updated(
	collision_point: Vector3,
	collision_normal: Vector3,
	collision_color: Color,
	distance: float,
	colliding: bool
)
## Emitted once per completed grid, including manual captures.
signal grid_updated
## Center ray changed from a miss to a hit, or from a hit to a miss.
## These track samples, including manual casts, rather than the enabled flag.
signal hit_started
signal hit_ended
signal collision_blanket_updated(faces: PackedVector3Array)
signal _readback_completed

enum CollisionBlanketMode {
	## Watertight normal-curved triangle mesh connecting every 2x2 ray cell through a tangent-projected center.
	PER_VERTEX = 0,
	## Single connected watertight square-face mesh centered on each ray hit point,
	## driven by each hit's position and surface normal (works even for 1x1).
	PER_FACE = 1,
}

enum ProjectionMode {
	## Parallel rays arranged in a rectangular grid of width/height `sensor_size`.
	ORTHOGONAL = 0,
	## Diverging rays fanning out from the sensor origin across `fov` degrees (LiDAR / depth frustum).
	PERSPECTIVE = 1,
}

enum NormalSource {
	## Uses Forward+ normal_roughness buffer when available, falling back to depth reconstruction on Mobile/Compatibility.
	AUTO = 0,
	## Always reconstructs geometric normals from the 3x3 depth neighborhood (ideal for vertex-displaced shaders without custom normals).
	DEPTH_RECONSTRUCTED = 1,
}

const COLLISION_POINT_ID: int = 0
const COLLISION_NORMAL_ID: int = 1
const COLLISION_COLOR_ID: int = 2
const DISTANCE_ID: int = 3

const VISUALIZE_ALWAYS: int = 0
const VISUALIZE_EDITOR_AND_DEBUG: int = 1
const VISUALIZE_EDITOR: int = 2
const VISUALIZE_DISABLED: int = 3

const _CAMERA_NEAR: float = 0.005
const _MIN_TARGET_LENGTH: float = 0.0001
const _MAX_GRID_DIM: int = 64
const _TILE_SIZE: int = 3
const _DEFAULT_ORTHO_SENSOR_SIZE: float = 2.5
const _DEFAULT_PERSP_SENSOR_SIZE: float = 0.005

const _OVERLAY_SHADER: Shader = preload("overlay.gdshader")
const _CONE_OUTLINE_SHADER_CODE: String = """shader_type spatial;
render_mode unshaded, cull_front, shadows_disabled, fog_disabled;
uniform float outline_width = 0.002;
void vertex() {
	vec3 dir = length(VERTEX) > 1e-6 ? normalize(VERTEX) : NORMAL;
	VERTEX += dir * outline_width;
}
void fragment() {
	ALBEDO = vec3(0.0);
}
"""

# Shared lightweight resources across all ProximitySensor instances.
static var _shared_environment: Environment
static var _shared_vis_material: StandardMaterial3D
static var _shared_cone_outline_shader: Shader
static var _shared_compat_quad: QuadMesh

@export var enabled: bool = true:
	set(value):
		enabled = value
		if is_node_ready():
			_apply_enabled_state()

@export var target_position: Vector3 = Vector3(0.0, -1.0, 0.0):
	set(value):
		target_position = value
		if is_node_ready():
			_sync_camera_transform()
			if _is_vis:
				_update_visualization()

@export_flags_3d_render var cull_mask: int = 1:
	set(value):
		cull_mask = value
		if is_node_ready():
			_update_camera_cull_mask()

@export_group("Multi-Ray Grid")
## Number of tiled rays (columns x rows) cast simultaneously from a single camera.
## Use (1, 1) for a single ray, (16, 1) for a 2D scanline, or (8, 8) for a 64-ray grid.
@export var grid_size: Vector2i = Vector2i.ONE:
	set(value):
		var clamped := Vector2i(clampi(value.x, 1, _MAX_GRID_DIM), clampi(value.y, 1, _MAX_GRID_DIM))
		if grid_size == clamped and _arrays_initialized:
			return
		grid_size = clamped
		_resize_result_arrays()
		if is_node_ready():
			_update_viewport_and_projection()
			_readback_completed.emit() # Release manual callers whose grid was invalidated.
			if generate_collision_blanket:
				_collision_blanket_dirty = true
			if _is_vis:
				_resize_visualization_multimeshes()
				_update_visualization()

@export var projection_mode: ProjectionMode = ProjectionMode.ORTHOGONAL:
	set(value):
		if projection_mode == value:
			return
		projection_mode = value
		sensor_size = (
			_DEFAULT_PERSP_SENSOR_SIZE
			if projection_mode == ProjectionMode.PERSPECTIVE
			else _DEFAULT_ORTHO_SENSOR_SIZE
		)
		notify_property_list_changed()
		if is_node_ready():
			_update_viewport_and_projection()
			_sync_camera_transform()
			if _is_vis:
				_update_visualization()

## Width/height of the orthogonal ray footprint in meters (primary axis when grid_size is non-square).
## Shown in ORTHOGONAL mode (defaults to 2.5 m). Hidden and reset to 0.005 m in PERSPECTIVE mode.
@export_range(0.0005, 100.0, 0.005, "or_greater", "suffix:m") var sensor_size: float = _DEFAULT_ORTHO_SENSOR_SIZE:
	set(value):
		sensor_size = maxf(value, 0.0005)
		if is_node_ready():
			_update_viewport_and_projection()
			if _is_vis:
				_update_visualization()

## Field of view in degrees (shown only when projection_mode is PERSPECTIVE).
@export_range(1.0, 170.0, 0.5, "suffix:°") var fov: float = 60.0:
	set(value):
		fov = clampf(value, 1.0, 170.0)
		if is_node_ready():
			_update_viewport_and_projection()
			if _is_vis:
				_update_visualization()

@export_group("Sensor Options")
@export var normal_source: NormalSource = NormalSource.AUTO:
	set(value):
		normal_source = value
		if _compositor_effect != null:
			_compositor_effect.force_depth_normal = (normal_source == NormalSource.DEPTH_RECONSTRUCTED)

@export_range(0.0, 10.0, 0.001, "or_greater", "suffix:s") var update_interval: float = 0.0:
	set(value):
		update_interval = maxf(value, 0.0)

@export var async_readback: bool = true:
	set(value):
		async_readback = value
		if _compositor_effect != null:
			_compositor_effect.async_readback = async_readback

@export var unshaded_capture: bool = true:
	set(value):
		unshaded_capture = value
		if _sub_viewport != null:
			_sub_viewport.debug_draw = Viewport.DEBUG_DRAW_UNSHADED if unshaded_capture else Viewport.DEBUG_DRAW_DISABLED

@export_group("Collision Blanket")
## Generates a dynamic world-space StaticBody3D ConcavePolygonShape3D "Collision Blanket" draped over ray hits.
## Updated after each physics step (post-physics deferred) so rolling bodies stay stable without "carpet-pull" impulses.
@export var generate_collision_blanket: bool = false:
	set(value):
		generate_collision_blanket = value
		if is_node_ready():
			_refresh_collision_blanket_state()

@export var collision_blanket_mode: CollisionBlanketMode = CollisionBlanketMode.PER_VERTEX:
	set(value):
		collision_blanket_mode = value
		if is_node_ready():
			_sync_compositor_blanket_settings()
			if generate_collision_blanket:
				_has_pending_gpu_blanket = false
				_collision_blanket_dirty = true

## Physics collision_layer assigned to the generated Collision Blanket StaticBody3D.
@export_flags_3d_physics var collision_blanket_layer: int = 1:
	set(value):
		collision_blanket_layer = value
		if _blanket_body != null:
			_blanket_body.collision_layer = collision_blanket_layer

## Physics collision_mask assigned to the generated Collision Blanket StaticBody3D (also used to wake sleeping RigidBody3Ds).
@export_flags_3d_physics var collision_blanket_mask: int = 1:
	set(value):
		collision_blanket_mask = value
		if _blanket_body != null:
			_blanket_body.collision_mask = collision_blanket_mask

@export var collision_blanket_physics_material: PhysicsMaterial:
	set(value):
		collision_blanket_physics_material = value
		if _blanket_body != null:
			_blanket_body.physics_material_override = collision_blanket_physics_material

## Maximum allowed triangle edge length in meters (0.0 = connect all hitting rays without filtering).
@export_range(0.0, 50.0, 0.05, "or_greater", "suffix:m") var collision_blanket_max_edge_length: float = 0.0:
	set(value):
		collision_blanket_max_edge_length = maxf(value, 0.0)
		if is_node_ready():
			_sync_compositor_blanket_settings()
			if generate_collision_blanket:
				_has_pending_gpu_blanket = false
				_collision_blanket_dirty = true

@export var collision_blanket_backface: bool = false:
	set(value):
		collision_blanket_backface = value
		if _blanket_shape != null:
			_blanket_shape.backface_collision = collision_blanket_backface

@export_group("Debug Visualizer")
@export_enum("Always", "Editor&Debug(Visible Collision Shapes)", "Editor", "Disabled") var Visualize: int = VISUALIZE_EDITOR:
	set(value):
		Visualize = value
		if is_node_ready():
			_refresh_visualization_state()

@export_range(10.0, 500.0, 1.0, "or_greater") var Visualization_Thickness: float = 100.0:
	set(value):
		Visualization_Thickness = maxf(value, 1.0)
		if is_node_ready() and _is_vis:
			_update_visualization_thickness()
			_update_visualization()

@export var show_normal_arrows: bool = true:
	set(value):
		show_normal_arrows = value
		if is_node_ready() and _is_vis:
			_update_visualization()

## Renders a wireframe overlay of the generated Collision Blanket (only active when `generate_collision_blanket` is enabled).
@export var show_collision_blanket: bool = true:
	set(value):
		show_collision_blanket = value
		if is_node_ready():
			_refresh_collision_blanket_state()

## When enabled, pointer arrows and hit spheres match the detected collision color (with a black outline for contrast).
@export var pointer_use_hit_color: bool = true:
	set(value):
		pointer_use_hit_color = value
		if is_node_ready() and _is_vis:
			_update_visualization()

@export_range(1, 20) var visualization_layer: int = 20:
	set(value):
		visualization_layer = clampi(value, 1, 20)
		if is_node_ready():
			_update_visualization_layers()
			_update_camera_cull_mask()

@export_color_no_alpha var ray_color: Color = Color(0.0, 0.6484, 1.0):
	set(value):
		ray_color = value
		if is_node_ready() and _is_vis:
			_update_visualization()

@export_color_no_alpha var ray_hit_color: Color = Color(0.9569, 0.2353, 0.302):
	set(value):
		ray_hit_color = value
		if is_node_ready() and _is_vis:
			_update_visualization()

@export_color_no_alpha var pointer_color: Color = Color(0.6, 0.5, 0.9):
	set(value):
		pointer_color = value
		if is_node_ready() and _is_vis:
			_update_visualization()

@export_color_no_alpha var collision_blanket_color: Color = Color(0.15, 0.95, 0.55):
	set(value):
		collision_blanket_color = value
		if _vis_blanket_wire_mat != null:
			_vis_blanket_wire_mat.albedo_color = collision_blanket_color

# Single-ray (center ray) latest results — 100% backward compatible.
var last_collision_point: Vector3 = Vector3.ZERO
var last_collision_color: Color = Color.BLACK
var last_collision_normal: Vector3 = Vector3.ZERO
var last_distance: float = 0.0
var last_is_colliding: bool = false

# Full multi-ray grid results (flat row-major: index = y * grid_size.x + x).
var collision_points: PackedVector3Array = PackedVector3Array()
var collision_normals: PackedVector3Array = PackedVector3Array()
var collision_colors: PackedColorArray = PackedColorArray()
var collision_distances: PackedFloat32Array = PackedFloat32Array()
var collision_hits: PackedByteArray = PackedByteArray()

# The render thread echoes the request metadata with the corresponding bytes.
var _request_id := 0
var _sample: Dictionary = {}
var _compat_stamp: Dictionary = {}
var _discard_before := 0
var _arrays_initialized: bool = false
var _sub_viewport: SubViewport
var _camera_3d: Camera3D
var _use_rd_backend: bool = false
var _compositor_effect: ProximitySensorCompositorEffect
var _overlay_mesh_instance: MeshInstance3D
var _overlay_material: ShaderMaterial

var _target_length: float = 1.0
var _ray_direction: Vector3 = Vector3.DOWN
var _elapsed_since_update: float = 0.0
var _compat_readback_pending: bool = false
var _compat_cam_transform: Transform3D = Transform3D.IDENTITY
var _compat_grid_size: Vector2i = Vector2i.ONE
var _compat_is_perspective: bool = false
var _compat_cam_far: float = 1.005
var _compat_sensor_size: float = _DEFAULT_ORTHO_SENSOR_SIZE
var _compat_fov: float = 60.0

# Batched GPU-instanced MultiMesh debug visualization
var _vis_root: Node3D
var _vis_rays_mmi: MultiMeshInstance3D
var _vis_endpoints_mmi: MultiMeshInstance3D
var _vis_hit_spheres_mmi: MultiMeshInstance3D
var _vis_arrow_bodies_mmi: MultiMeshInstance3D
var _vis_arrow_heads_mmi: MultiMeshInstance3D
var _vis_ray_mesh: CylinderMesh
var _vis_sphere_mesh: SphereMesh
var _vis_hit_sphere_mesh: SphereMesh
var _vis_arrow_body_mesh: CylinderMesh
var _vis_arrow_head_mesh: CylinderMesh
var _vis_pointer_mat: StandardMaterial3D
var _vis_pointer_outline_mat: StandardMaterial3D
var _vis_cone_mat: StandardMaterial3D
var _vis_cone_outline_mat: ShaderMaterial
var _is_vis: bool = false

# Dynamic post-physics Collision Blanket resources (stationary world-space StaticBody3D)
var _blanket_body: StaticBody3D
var _blanket_shape_node: CollisionShape3D
var _blanket_shape: ConcavePolygonShape3D
var _blanket_faces: PackedVector3Array = PackedVector3Array()
var _pending_gpu_faces: PackedVector3Array = PackedVector3Array()
var _pending_gpu_edges: PackedVector3Array = PackedVector3Array()
var _has_pending_gpu_blanket: bool = false
var _collision_blanket_dirty: bool = false
var _collision_blanket_update_queued: bool = false
var _last_blanket_checksum: float = NAN
var _wake_box: BoxShape3D
var _wake_query: PhysicsShapeQueryParameters3D
var _vis_blanket_wire_mi: MeshInstance3D
var _vis_blanket_wire_mesh: ArrayMesh
var _vis_blanket_wire_mat: StandardMaterial3D


func _validate_property(property: Dictionary) -> void:
	if property.name == &"fov" and projection_mode == ProjectionMode.ORTHOGONAL:
		property.usage &= ~PROPERTY_USAGE_EDITOR
	elif property.name == &"sensor_size" and projection_mode == ProjectionMode.PERSPECTIVE:
		property.usage &= ~PROPERTY_USAGE_EDITOR


func _property_can_revert(property: StringName) -> bool:
	return property == &"sensor_size"


func _property_get_revert(property: StringName) -> Variant:
	if property == &"sensor_size":
		return (
			_DEFAULT_PERSP_SENSOR_SIZE
			if projection_mode == ProjectionMode.PERSPECTIVE
			else _DEFAULT_ORTHO_SENSOR_SIZE
		)
	return null


func _ready() -> void:
	_resize_result_arrays()
	_use_rd_backend = RenderingServer.get_rendering_device() != null
	_setup_subviewport_and_camera()
	_update_viewport_and_projection()
	_sync_camera_transform()
	_refresh_visualization_state()
	_refresh_collision_blanket_state()
	_apply_enabled_state()


func _enter_tree() -> void:
	if _use_rd_backend and _camera_3d != null and _compositor_effect == null:
		_attach_compositor_effect()


func _exit_tree() -> void:
	_discard_before = _request_id + 1
	_readback_completed.emit()
	if _compat_readback_pending and RenderingServer.frame_post_draw.is_connected(_on_compat_frame_post_draw):
		RenderingServer.frame_post_draw.disconnect(_on_compat_frame_post_draw)
	_compat_readback_pending = false
	if _compositor_effect != null:
		_compositor_effect.dispose()
		_compositor_effect = null
	if _camera_3d != null:
		_camera_3d.compositor = null


func _process(delta: float) -> void:
	if not enabled:
		return
	if update_interval > 0.0:
		_elapsed_since_update += delta
		if _elapsed_since_update < update_interval:
			return
		_elapsed_since_update = fmod(_elapsed_since_update, update_interval)
	_trigger_capture()


func _physics_process(_delta: float) -> void:
	# Runs right after PhysicsServer3D.step() has calculated the current physics tick.
	# Deferring the shape swap to the end of the physics frame ensures rolling bodies
	# experience pure static geometry without mid-step depenetration spikes or carpet-pull impulses.
	if _collision_blanket_dirty and not _collision_blanket_update_queued:
		_collision_blanket_dirty = false
		_collision_blanket_update_queued = true
		call_deferred(&"_apply_collision_blanket_update")


#region Setup

static func _get_shared_environment() -> Environment:
	if _shared_environment == null:
		_shared_environment = Environment.new()
		_shared_environment.background_mode = Environment.BG_COLOR
		_shared_environment.background_color = Color.BLACK
		_shared_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	return _shared_environment


static func _get_shared_vis_material() -> StandardMaterial3D:
	if _shared_vis_material == null:
		_shared_vis_material = StandardMaterial3D.new()
		_shared_vis_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_shared_vis_material.vertex_color_use_as_albedo = true
		_shared_vis_material.vertex_color_is_srgb = true
		_shared_vis_material.disable_fog = true
		_shared_vis_material.disable_receive_shadows = true
	return _shared_vis_material


func _resize_result_arrays() -> void:
	_discard_before = _request_id + 1
	_sample = {}
	_has_pending_gpu_blanket = false
	last_is_colliding = false
	last_collision_point = Vector3.ZERO
	last_collision_normal = Vector3.ZERO
	last_collision_color = Color.BLACK
	last_distance = 0.0
	var count := grid_size.x * grid_size.y
	collision_points.resize(count)
	collision_normals.resize(count)
	collision_colors.resize(count)
	collision_distances.resize(count)
	collision_hits.resize(count)
	collision_hits.fill(0)
	collision_points.fill(Vector3.ZERO)
	collision_normals.fill(Vector3.ZERO)
	collision_colors.fill(Color.BLACK)
	collision_distances.fill(0.0)
	_arrays_initialized = true


func _setup_subviewport_and_camera() -> void:
	# Clean up any stale internal viewport left behind by an editor @tool hot-reload.
	for child in get_children(true):
		if child is SubViewport and child.has_meta(&"_proximity_sensor_internal"):
			child.queue_free()

	_sub_viewport = SubViewport.new()
	_sub_viewport.set_meta(&"_proximity_sensor_internal", true)
	_sub_viewport.size = grid_size * _TILE_SIZE
	_sub_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	_sub_viewport.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
	_sub_viewport.handle_input_locally = false
	_sub_viewport.gui_disable_input = true
	_sub_viewport.audio_listener_enable_2d = false
	_sub_viewport.audio_listener_enable_3d = false
	_sub_viewport.canvas_cull_mask = 0
	_sub_viewport.msaa_3d = Viewport.MSAA_DISABLED
	_sub_viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	_sub_viewport.use_taa = false
	_sub_viewport.use_debanding = false
	_sub_viewport.anisotropic_filtering_level = Viewport.ANISOTROPY_DISABLED
	_sub_viewport.positional_shadow_atlas_size = 0
	_sub_viewport.positional_shadow_atlas_quad_0 = Viewport.SHADOW_ATLAS_QUADRANT_SUBDIV_DISABLED
	_sub_viewport.positional_shadow_atlas_quad_1 = Viewport.SHADOW_ATLAS_QUADRANT_SUBDIV_DISABLED
	_sub_viewport.positional_shadow_atlas_quad_2 = Viewport.SHADOW_ATLAS_QUADRANT_SUBDIV_DISABLED
	_sub_viewport.positional_shadow_atlas_quad_3 = Viewport.SHADOW_ATLAS_QUADRANT_SUBDIV_DISABLED
	_sub_viewport.use_occlusion_culling = true
	# Use linear RGBA16F on Forward+/Mobile (avoids Mobile's 10-bit 0.5x luminance scaling);
	# use standard RGBA8 on Compatibility for exact 18-bit error-tolerant channel packing.
	_sub_viewport.use_hdr_2d = _use_rd_backend
	_sub_viewport.debug_draw = Viewport.DEBUG_DRAW_UNSHADED if unshaded_capture else Viewport.DEBUG_DRAW_DISABLED
	add_child(_sub_viewport, false, Node.INTERNAL_MODE_BACK)

	_camera_3d = Camera3D.new()
	_camera_3d.near = _CAMERA_NEAR
	_camera_3d.far = _CAMERA_NEAR + 1.0
	_camera_3d.environment = _get_shared_environment()
	_sub_viewport.add_child(_camera_3d)
	_update_camera_cull_mask()

	if _use_rd_backend:
		_attach_compositor_effect()
	else:
		_setup_compat_overlay()


func _attach_compositor_effect() -> void:
	_compositor_effect = ProximitySensorCompositorEffect.new()
	_compositor_effect.async_readback = async_readback
	_compositor_effect.force_depth_normal = (normal_source == NormalSource.DEPTH_RECONSTRUCTED)
	_compositor_effect.grid_size = grid_size
	_compositor_effect.is_perspective = (projection_mode == ProjectionMode.PERSPECTIVE)
	_compositor_effect.cam_near = _CAMERA_NEAR
	_compositor_effect.sensor_size = sensor_size
	_compositor_effect.fov_deg = fov
	_compositor_effect.result_callback = _on_rd_readback
	_sync_compositor_blanket_settings()
	var comp := Compositor.new()
	comp.compositor_effects = [_compositor_effect]
	_camera_3d.compositor = comp


func _sync_compositor_blanket_settings() -> void:
	if _compositor_effect == null:
		return
	var want_wire := generate_collision_blanket and show_collision_blanket and _should_visualize()
	_compositor_effect.build_blanket = generate_collision_blanket
	_compositor_effect.blanket_per_face = (collision_blanket_mode == CollisionBlanketMode.PER_FACE)
	_compositor_effect.blanket_collect_edges = want_wire
	_compositor_effect.blanket_max_edge_length = collision_blanket_max_edge_length
	_compositor_effect.sensor_size = sensor_size
	_compositor_effect.fov_deg = fov


func _setup_compat_overlay() -> void:
	if _shared_compat_quad == null:
		_shared_compat_quad = QuadMesh.new()
		_shared_compat_quad.size = Vector2.ONE

	_overlay_material = ShaderMaterial.new()
	_overlay_material.shader = _OVERLAY_SHADER
	_overlay_material.set_shader_parameter(&"expected_vp_size", Vector2(grid_size * _TILE_SIZE))
	_overlay_material.set_shader_parameter(&"cam_near", _CAMERA_NEAR)
	_overlay_material.set_shader_parameter(&"cam_far", _camera_3d.far)

	_overlay_mesh_instance = MeshInstance3D.new()
	_overlay_mesh_instance.mesh = _shared_compat_quad
	_overlay_mesh_instance.material_override = _overlay_material
	_overlay_mesh_instance.extra_cull_margin = 16384.0
	_overlay_mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_overlay_mesh_instance.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	# Visible to all layers so cull_mask changes never hide it from the sensor camera;
	# vertex shader clips it offscreen for every viewport whose size doesn't match this sensor.
	_overlay_mesh_instance.layers = 1048575
	_camera_3d.add_child(_overlay_mesh_instance)


func _update_viewport_and_projection() -> void:
	if _sub_viewport == null or _camera_3d == null:
		return

	var vp_size := grid_size * _TILE_SIZE
	if _sub_viewport.size != vp_size:
		_sub_viewport.size = vp_size

	var is_persp := (projection_mode == ProjectionMode.PERSPECTIVE)
	_camera_3d.projection = Camera3D.PROJECTION_PERSPECTIVE if is_persp else Camera3D.PROJECTION_ORTHOGONAL
	_camera_3d.keep_aspect = Camera3D.KEEP_WIDTH if grid_size.x >= grid_size.y else Camera3D.KEEP_HEIGHT
	_camera_3d.size = sensor_size
	_camera_3d.fov = fov

	if _compositor_effect != null:
		_compositor_effect.grid_size = grid_size
		_compositor_effect.is_perspective = is_persp
		_compositor_effect.cam_near = _CAMERA_NEAR
		_compositor_effect.sensor_size = sensor_size
		_compositor_effect.fov_deg = fov
	if _overlay_material != null:
		_overlay_material.set_shader_parameter(&"expected_vp_size", Vector2(vp_size))


func _apply_enabled_state() -> void:
	set_process(enabled)
	# Disabling stops new automatic captures. Allow any requested UPDATE_ONCE
	# to finish so manual callers always receive their result.
	if _compositor_effect != null:
		_compositor_effect.enabled = true


func _update_camera_cull_mask() -> void:
	if _camera_3d == null:
		return
	var mask := cull_mask
	if _is_vis:
		mask &= ~(1 << (visualization_layer - 1))
	_camera_3d.cull_mask = mask


func _sync_camera_transform() -> bool:
	if _camera_3d == null or not is_inside_tree():
		return false

	var world_target_vec := global_basis * target_position
	var length := world_target_vec.length()
	if length < _MIN_TARGET_LENGTH:
		_target_length = 0.0
		return false

	_target_length = length
	_ray_direction = world_target_vec / length

	var is_persp := (projection_mode == ProjectionMode.PERSPECTIVE)
	var cam_far := maxf(_target_length, _CAMERA_NEAR + 0.001) if is_persp else (_target_length + _CAMERA_NEAR)
	if not is_equal_approx(_camera_3d.far, cam_far):
		_camera_3d.far = cam_far
		if _overlay_material != null:
			_overlay_material.set_shader_parameter(&"cam_far", cam_far)

	# For Orthogonal: shift backwards by _CAMERA_NEAR so near plane lies exactly on global_position.
	# For Perspective: keep camera origin at global_position so all diverging rays originate there.
	var cam_pos := global_position if is_persp else (global_position - _ray_direction * _CAMERA_NEAR)
	var look_target := global_position + world_target_vec
	_camera_3d.global_position = cam_pos
	_safe_look_at(_camera_3d, look_target)
	return true


static func _safe_look_at(node: Node3D, target: Vector3) -> void:
	var dir := target - node.global_position
	if dir.length_squared() < 1e-10:
		return
	var dir_n := dir.normalized()
	var up := Vector3.UP if absf(dir_n.dot(Vector3.UP)) < 0.999 else Vector3.RIGHT
	node.look_at(target, up)


static func _compute_ray_view_endpoints(
	rx: int,
	ry: int,
	g_size: Vector2i,
	is_persp: bool,
	s_size: float,
	fov_deg: float,
	cam_far: float
) -> Array[Vector3]:
	var gx := float(g_size.x)
	var gy := float(g_size.y)
	var aspect := gx / gy
	var u := (float(rx) + 0.5) / gx
	var v := (float(ry) + 0.5) / gy

	if is_persp:
		var tan_hx: float
		var tan_hy: float
		if g_size.x >= g_size.y:
			tan_hx = tan(deg_to_rad(fov_deg * 0.5))
			tan_hy = tan_hx / aspect
		else:
			tan_hy = tan(deg_to_rad(fov_deg * 0.5))
			tan_hx = tan_hy * aspect
		var nx := u * 2.0 - 1.0
		var ny := 1.0 - v * 2.0
		var end_v := Vector3(nx * tan_hx * cam_far, ny * tan_hy * cam_far, -cam_far)
		return [Vector3.ZERO, end_v]
	else:
		var ortho_w: float
		var ortho_h: float
		if g_size.x >= g_size.y:
			ortho_w = s_size
			ortho_h = s_size / aspect
		else:
			ortho_h = s_size
			ortho_w = s_size * aspect
		var vx := (u - 0.5) * ortho_w
		var vy := (0.5 - v) * ortho_h
		return [Vector3(vx, vy, -_CAMERA_NEAR), Vector3(vx, vy, -cam_far)]

#endregion


#region Capture & Readback

func _trigger_capture() -> int:
	_request_id += 1
	var stamp := {
		"id": _request_id,
		"frame": Engine.get_process_frames(),
		"usec": Time.get_ticks_usec(),
		"origin": global_position,
		"blanket_mode": collision_blanket_mode,
		"edge_length": collision_blanket_max_edge_length,
	}
	if not _sync_camera_transform():
		_apply_empty_results(stamp)
		return stamp.id

	if _use_rd_backend:
		if _compositor_effect == null:
			_attach_compositor_effect()
		RenderingServer.call_on_render_thread(_compositor_effect.submit.bind(stamp))
		_sub_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	else:
		_compat_stamp = stamp
		_compat_cam_transform = _camera_3d.global_transform
		_compat_grid_size = grid_size
		_compat_is_perspective = (projection_mode == ProjectionMode.PERSPECTIVE)
		_compat_cam_far = _camera_3d.far
		_compat_sensor_size = sensor_size
		_compat_fov = fov
		_sub_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
		if not _compat_readback_pending:
			_compat_readback_pending = true
			RenderingServer.frame_post_draw.connect(_on_compat_frame_post_draw, CONNECT_ONE_SHOT)
	return stamp.id


func _apply_empty_results(stamp: Dictionary) -> void:
	_has_pending_gpu_blanket = false
	var count := grid_size.x * grid_size.y
	if collision_points.size() != count:
		_resize_result_arrays()
	for i in count:
		collision_points[i] = global_position
		collision_normals[i] = Vector3.ZERO
		collision_colors[i] = Color.BLACK
		collision_distances[i] = 0.0
		collision_hits[i] = 0
	_finalize_grid_update(stamp)


func _on_rd_readback(bytes: PackedByteArray, active_grid: Vector2i, layout: Dictionary) -> void:
	if not is_inside_tree():
		return
	var stamp: Dictionary = layout.stamp
	if stamp.id < _discard_before or stamp.id <= get_sample_id():
		return
	if active_grid != grid_size:
		return # Discard stale frame from before grid_size changed.

	var n: int = layout["n"]
	if bytes.size() < int(layout["total_bytes"]):
		return

	# Zero-loop C++ bulk unpack directly from GPU Struct-of-Arrays output buffer.
	var off_pts := int(layout["off_pts"]) * 4
	var off_nrm := int(layout["off_nrm"]) * 4
	var off_col := int(layout["off_col"]) * 4
	var off_dist := int(layout["off_dist"]) * 4
	var off_hits := int(layout["off_hits"]) * 4

	collision_points = bytes.slice(off_pts, off_pts + n * 12).to_vector3_array()
	collision_normals = bytes.slice(off_nrm, off_nrm + n * 12).to_vector3_array()
	collision_colors = bytes.slice(off_col, off_col + n * 16).to_color_array()
	collision_distances = bytes.slice(off_dist, off_dist + n * 4).to_float32_array()
	collision_hits = bytes.slice(off_hits, off_hits + n)

	if (layout["want_blanket"] and generate_collision_blanket
			and stamp.blanket_mode == collision_blanket_mode
			and stamp.edge_length == collision_blanket_max_edge_length):
		var tri_count := mini(bytes.decode_u32(0), int(layout["max_tris"]))
		var off_faces := int(layout["off_faces"]) * 4
		if tri_count > 0:
			_pending_gpu_faces = bytes.slice(off_faces, off_faces + tri_count * 36).to_vector3_array()
		else:
			_pending_gpu_faces = PackedVector3Array()

		if layout["want_edges"]:
			var edge_verts := mini(bytes.decode_u32(4), int(layout["max_edge_verts"]))
			var off_edges := int(layout["off_edges"]) * 4
			if edge_verts >= 2:
				_pending_gpu_edges = bytes.slice(off_edges, off_edges + edge_verts * 12).to_vector3_array()
			else:
				_pending_gpu_edges = PackedVector3Array()
		else:
			_pending_gpu_edges = PackedVector3Array()
		_has_pending_gpu_blanket = true
	else:
		_has_pending_gpu_blanket = false

	_finalize_grid_update(stamp)


func _on_compat_frame_post_draw() -> void:
	_compat_readback_pending = false
	if not is_inside_tree() or _sub_viewport == null:
		return
	if _compat_grid_size != grid_size or _compat_stamp.id < _discard_before or _compat_stamp.id <= get_sample_id():
		return

	var tex := _sub_viewport.get_texture()
	if tex == null:
		return
	var img := tex.get_image()
	if img == null or img.get_width() < _compat_grid_size.x * _TILE_SIZE or img.get_height() < _compat_grid_size.y * _TILE_SIZE:
		return

	var gx := _compat_grid_size.x
	var gy := _compat_grid_size.y
	var count := gx * gy
	if collision_points.size() != count:
		_resize_result_arrays()

	var cam_xf := _compat_cam_transform
	var ray_dir_fallback := (-cam_xf.basis.z).normalized()
	var depth_range := maxf(_compat_cam_far - _CAMERA_NEAR, 1e-6)

	for ry in gy:
		var py := ry * _TILE_SIZE
		for rx in gx:
			var px := rx * _TILE_SIZE
			var idx := ry * gx + rx

			var p_depth_hi := img.get_pixel(px, py)
			var p_depth_lo := img.get_pixel(px + 1, py + 1)
			var p_normal := img.get_pixel(px + 1, py)
			var p_color := img.get_pixel(px + 2, py)
			var p_hit := img.get_pixel(px, py + 1)

			var hit := p_hit.r > 0.5
			var endpoints := _compute_ray_view_endpoints(
				rx, ry, _compat_grid_size, _compat_is_perspective,
				_compat_sensor_size, _compat_fov, _compat_cam_far
			)
			var start_v := endpoints[0]
			var end_v := endpoints[1]

			if hit:
				var norm_depth := _unpack_24bit_split(p_depth_hi, p_depth_lo)
				var linear_z := _CAMERA_NEAR + norm_depth * depth_range
				var view_pos: Vector3
				var dist: float
				if _compat_is_perspective:
					var frac := linear_z / maxf(_compat_cam_far, 1e-6)
					view_pos = end_v * frac
					dist = view_pos.length()
				else:
					view_pos = Vector3(start_v.x, start_v.y, -linear_z)
					dist = maxf(linear_z - _CAMERA_NEAR, 0.0)

				collision_points[idx] = cam_xf * view_pos
				collision_distances[idx] = dist
				collision_hits[idx] = 1
				var raw_n := Vector3(
					clampf((p_normal.r * 255.0 - 128.0) / 127.0, -1.0, 1.0),
					clampf((p_normal.g * 255.0 - 128.0) / 127.0, -1.0, 1.0),
					clampf((p_normal.b * 255.0 - 128.0) / 127.0, -1.0, 1.0)
				)
				collision_normals[idx] = raw_n.normalized() if raw_n.length_squared() > 1e-6 else -ray_dir_fallback
				collision_colors[idx] = Color(p_color.r, p_color.g, p_color.b, 1.0)
			else:
				collision_points[idx] = cam_xf * end_v
				collision_distances[idx] = end_v.length() if _compat_is_perspective else maxf(_compat_cam_far - _CAMERA_NEAR, 0.0)
				collision_hits[idx] = 0
				collision_normals[idx] = Vector3.ZERO
				collision_colors[idx] = Color.BLACK

	_finalize_grid_update(_compat_stamp)


static func _unpack_24bit_split(hi: Color, lo: Color) -> float:
	var n0 := clampi(roundi(hi.r * 255.0) >> 4, 0, 15)
	var n1 := clampi(roundi(hi.g * 255.0) >> 4, 0, 15)
	var n2 := clampi(roundi(hi.b * 255.0) >> 4, 0, 15)
	var n3 := clampi(roundi(lo.r * 255.0) >> 4, 0, 15)
	var n4 := clampi(roundi(lo.g * 255.0) >> 4, 0, 15)
	var n5 := clampi(roundi(lo.b * 255.0) >> 4, 0, 15)
	var scaled := (n0 << 20) | (n1 << 16) | (n2 << 12) | (n3 << 8) | (n4 << 4) | n5
	return float(scaled) / 16777215.0


func _finalize_grid_update(stamp: Dictionary) -> void:
	_sample = stamp
	_sample["latency_ms"] = (Time.get_ticks_usec() - int(stamp.usec)) / 1000.0
	_sample["latency_frames"] = Engine.get_process_frames() - int(stamp.frame)
	var was_hit := last_is_colliding
	var center_idx := get_center_ray_index()
	if center_idx >= 0 and center_idx < collision_points.size():
		last_is_colliding = collision_hits[center_idx] != 0
		last_collision_point = collision_points[center_idx]
		last_collision_normal = collision_normals[center_idx]
		last_collision_color = collision_colors[center_idx]
		last_distance = collision_distances[center_idx]

	if _is_vis:
		_update_visualization()

	if generate_collision_blanket:
		_collision_blanket_dirty = true

	collision_updated.emit(
		last_collision_point,
		last_collision_normal,
		last_collision_color,
		last_distance,
		last_is_colliding
	)
	if was_hit != last_is_colliding:
		if last_is_colliding:
			hit_started.emit()
		else:
			hit_ended.emit()
	grid_updated.emit()
	_readback_completed.emit()

#endregion


#region Public API

## Triggers a sensor capture and awaits the GPU result.
## Works regardless of whether `enabled` is true or false.
## Returns [collision_point, collision_normal, collision_color, distance] for the center ray.
func cast() -> Array:
	if not is_inside_tree():
		return [last_collision_point, last_collision_normal, last_collision_color, last_distance]
	if not is_node_ready():
		await ready
	# Older automatic readbacks must not satisfy a new manual request.
	var requested := _trigger_capture()
	while get_sample_id() < requested and requested >= _discard_before:
		await _readback_completed
	return [last_collision_point, last_collision_normal, last_collision_color, last_distance]


## Requests a capture and returns an independent copy. See get_snapshot().
func cast_all() -> Dictionary:
	await cast()
	return get_snapshot()


## Sequence number of the most recent completed capture. Zero means no sample.
## Requests coalesced in a single frame can leave gaps.
func get_sample_id() -> int:
	return _sample.get("id", 0)


## Milliseconds since capture was requested, including GPU and delivery delay.
## Returns -1 before the first sample or after resizing the grid.
func get_sample_age_ms() -> float:
	if _sample.is_empty():
		return -1.0
	return (Time.get_ticks_usec() - int(_sample.usec)) / 1000.0


## Request-to-result delay, measured in process frames. -1 if unavailable.
func get_latency_frames() -> int:
	return _sample.get("latency_frames", -1)


## Request-to-result delay in milliseconds, including the wait for rendering.
func get_latency_ms() -> float:
	return _sample.get("latency_ms", -1.0)


## Sensor world position when the last capture was requested. Null before capture.
func get_sample_origin() -> Variant:
	return _sample.get("origin")


## Independent snapshot of the latest grid. No new render. Usable while disabled.
## Prefer the packed arrays directly in tight loops to avoid copying.
func get_snapshot() -> Dictionary:
	return {
		"points": collision_points.duplicate(),
		"normals": collision_normals.duplicate(),
		"colors": collision_colors.duplicate(),
		"distances": collision_distances.duplicate(),
		"hits": collision_hits.duplicate(),
		"grid_size": grid_size,
		"sample_id": get_sample_id(),
		"origin": get_sample_origin(),
		"latency_ms": get_latency_ms(),
		"latency_frames": get_latency_frames(),
		"capture_usec": _sample.get("usec", 0),
	}


## Center ray used by the legacy single-ray API. Even grids round down/right.
func get_center_ray_index() -> int:
	return get_ray_index(grid_size.x >> 1, grid_size.y >> 1)


## Reads the last sample even while disabled. -1 selects the center.
## Returns an empty dictionary for a miss, invalid index or missing sample.
func get_hit(index: int = -1) -> Dictionary:
	if index == -1:
		index = get_center_ray_index()
	if index < 0 or index >= collision_hits.size() or collision_hits[index] == 0:
		return {}
	return {
		"index": index,
		"cell": Vector2i(index % grid_size.x, index / grid_size.x),
		"point": collision_points[index],
		"normal": collision_normals[index],
		"color": collision_colors[index],
		"distance": collision_distances[index],
		"sample_id": get_sample_id(),
	}


## Grid coordinates are zero-based. Out-of-bounds cells never wrap to another row.
func get_hit_at(x: int, y: int) -> Dictionary:
	if x < 0 or x >= grid_size.x or y < 0 or y >= grid_size.y:
		return {}
	return get_hit(get_ray_index(x, y))


## Hit with the shortest ray distance. Empty if every ray missed.
func get_closest_hit() -> Dictionary:
	var index := get_closest_hit_index()
	return get_hit(index) if index >= 0 else {}


## Fraction of the last grid that hit, including manual samples.
func get_hit_fraction() -> float:
	return float(collision_hits.count(1)) / get_ray_count()


## Indices of hit rays in row-major order. Optionally limit the ray distance.
func get_hit_indices(max_distance: float = INF) -> PackedInt32Array:
	var indices := PackedInt32Array()
	for i in collision_hits.size():
		if collision_hits[i] != 0 and collision_distances[i] <= max_distance:
			indices.append(i)
	return indices


func get_collision_point() -> Variant:
	if enabled and last_is_colliding:
		return last_collision_point
	return null


func get_collision_normal() -> Variant:
	if enabled and last_is_colliding:
		return last_collision_normal
	return null


func get_collision_color() -> Variant:
	if enabled and last_is_colliding:
		return last_collision_color
	return null


func get_collision_distance() -> float:
	if enabled and last_is_colliding:
		return last_distance
	return _target_length


func is_colliding() -> bool:
	return enabled and last_is_colliding


# --- Multi-Ray Grid Helpers ---

func get_ray_count() -> int:
	return grid_size.x * grid_size.y


func get_ray_index(x: int, y: int) -> int:
	return y * grid_size.x + x


func is_ray_colliding(index: int) -> bool:
	return enabled and index >= 0 and index < collision_hits.size() and collision_hits[index] != 0


func is_ray_colliding_2d(x: int, y: int) -> bool:
	if x < 0 or x >= grid_size.x or y < 0 or y >= grid_size.y:
		return false
	return is_ray_colliding(y * grid_size.x + x)


func get_ray_collision_point(index: int) -> Variant:
	if is_ray_colliding(index):
		return collision_points[index]
	return null


func get_ray_collision_normal(index: int) -> Variant:
	if is_ray_colliding(index):
		return collision_normals[index]
	return null


func get_ray_collision_color(index: int) -> Variant:
	if is_ray_colliding(index):
		return collision_colors[index]
	return null


func get_ray_collision_distance(index: int) -> float:
	if index >= 0 and index < collision_distances.size():
		return collision_distances[index]
	return _target_length


func get_any_colliding() -> bool:
	if not enabled:
		return false
	for h in collision_hits:
		if h != 0:
			return true
	return false


func get_hit_count() -> int:
	if not enabled:
		return 0
	return collision_hits.count(1)


## Returns the flat index of the closest colliding ray, or -1 if no ray is colliding.
func get_closest_hit_index() -> int:
	var best_idx := -1
	var best_dist := INF
	for i in collision_hits.size():
		if collision_hits[i] != 0 and collision_distances[i] < best_dist:
			best_dist = collision_distances[i]
			best_idx = i
	return best_idx


## Casts a world-space segment against the active physics layer. Call during
## _physics_process. Returns Godot's ray result only if this blanket is the
## first surface. Use a dedicated layer or exclude the rider's RID.
func intersect_blanket(from: Vector3, to: Vector3, exclude: Array[RID] = []) -> Dictionary:
	if not is_inside_tree() or _blanket_body == null or _blanket_faces.is_empty():
		return {}
	var query := PhysicsRayQueryParameters3D.create(from, to, collision_blanket_layer, exclude)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	return hit if hit.get("collider") == _blanket_body else {}


## Returns the generated stationary StaticBody3D when `generate_collision_blanket` is enabled.
func get_collision_blanket_body() -> StaticBody3D:
	return _blanket_body


## Returns the generated ConcavePolygonShape3D when `generate_collision_blanket` is enabled.
func get_collision_blanket_shape() -> ConcavePolygonShape3D:
	return _blanket_shape


## Returns the latest triangle faces array built for the Collision Blanket.
func get_collision_blanket_faces() -> PackedVector3Array:
	return _blanket_faces

#endregion


#region Collision Blanket (Post-Physics Update)

func _refresh_collision_blanket_state() -> void:
	if generate_collision_blanket:
		if _blanket_body == null:
			_setup_collision_blanket_body()
	else:
		_teardown_collision_blanket_body()

	var want_wire := generate_collision_blanket and show_collision_blanket and _should_visualize()
	if want_wire:
		if _vis_blanket_wire_mi == null:
			_setup_collision_blanket_wireframe()
	else:
		_teardown_collision_blanket_wireframe()

	set_physics_process(generate_collision_blanket)
	_sync_compositor_blanket_settings()
	if generate_collision_blanket:
		_has_pending_gpu_blanket = false
		_collision_blanket_dirty = true
	else:
		_has_pending_gpu_blanket = false
		_pending_gpu_faces = PackedVector3Array()
		_pending_gpu_edges = PackedVector3Array()
		_collision_blanket_dirty = false
		_last_blanket_checksum = NAN


func _setup_collision_blanket_body() -> void:
	# Clean up any stale body left behind by an editor @tool hot-reload.
	for child in get_children(true):
		if child is StaticBody3D and child.has_meta(&"_proximity_sensor_blanket_body"):
			child.queue_free()

	_blanket_shape = ConcavePolygonShape3D.new()
	_blanket_shape.backface_collision = collision_blanket_backface

	_blanket_shape_node = CollisionShape3D.new()
	_blanket_shape_node.shape = _blanket_shape

	_blanket_body = StaticBody3D.new()
	_blanket_body.set_meta(&"_proximity_sensor_blanket_body", true)
	# Pin at stationary world origin so moving the sensor never pulls the surface under bodies.
	_blanket_body.top_level = true
	_blanket_body.constant_linear_velocity = Vector3.ZERO
	_blanket_body.constant_angular_velocity = Vector3.ZERO
	_blanket_body.collision_layer = collision_blanket_layer
	_blanket_body.collision_mask = collision_blanket_mask
	_blanket_body.physics_material_override = collision_blanket_physics_material
	_blanket_body.add_child(_blanket_shape_node)
	add_child(_blanket_body, false, Node.INTERNAL_MODE_BACK)
	_blanket_body.global_transform = Transform3D.IDENTITY


func _teardown_collision_blanket_body() -> void:
	if is_instance_valid(_blanket_body):
		_blanket_body.queue_free()
	_blanket_body = null
	_blanket_shape_node = null
	_blanket_shape = null
	_blanket_faces = PackedVector3Array()


func _setup_collision_blanket_wireframe() -> void:
	for child in get_children(true):
		if child is MeshInstance3D and child.has_meta(&"_proximity_sensor_blanket_wire"):
			child.queue_free()

	_vis_blanket_wire_mat = StandardMaterial3D.new()
	_vis_blanket_wire_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_vis_blanket_wire_mat.albedo_color = collision_blanket_color
	_vis_blanket_wire_mat.disable_fog = true
	_vis_blanket_wire_mat.disable_receive_shadows = true

	_vis_blanket_wire_mesh = ArrayMesh.new()
	_vis_blanket_wire_mi = MeshInstance3D.new()
	_vis_blanket_wire_mi.set_meta(&"_proximity_sensor_blanket_wire", true)
	_vis_blanket_wire_mi.top_level = true
	_vis_blanket_wire_mi.mesh = _vis_blanket_wire_mesh
	_vis_blanket_wire_mi.material_override = _vis_blanket_wire_mat
	_vis_blanket_wire_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_vis_blanket_wire_mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	_vis_blanket_wire_mi.extra_cull_margin = 16384.0
	_vis_blanket_wire_mi.layers = 1 << (visualization_layer - 1)
	add_child(_vis_blanket_wire_mi, false, Node.INTERNAL_MODE_BACK)
	_vis_blanket_wire_mi.global_transform = Transform3D.IDENTITY


func _teardown_collision_blanket_wireframe() -> void:
	if is_instance_valid(_vis_blanket_wire_mi):
		_vis_blanket_wire_mi.queue_free()
	_vis_blanket_wire_mi = null
	_vis_blanket_wire_mesh = null
	_vis_blanket_wire_mat = null


func _apply_collision_blanket_update() -> void:
	_collision_blanket_update_queued = false
	if not is_inside_tree() or not generate_collision_blanket or _blanket_shape == null:
		return
	var want_wire := show_collision_blanket and _vis_blanket_wire_mesh != null

	var faces: PackedVector3Array
	var edges: PackedVector3Array
	if _use_rd_backend and _has_pending_gpu_blanket:
		# Zero-loop path: triangles & edges were already built and compacted on the GPU!
		faces = _pending_gpu_faces
		edges = _pending_gpu_edges
	else:
		# Compatibility (OpenGL) fallback (or first frame after toggling settings).
		var dominant_grid := float(maxi(grid_size.x, grid_size.y))
		var base_cell_size := maxf(sensor_size / dominant_grid, 0.02)
		var cam_basis := _camera_3d.global_basis if _camera_3d != null else global_basis
		var is_persp := (projection_mode == ProjectionMode.PERSPECTIVE)
		var built := ProximitySensorCollisionBlanket.build(
			grid_size,
			collision_points,
			collision_normals,
			collision_hits,
			-_ray_direction,
			collision_blanket_mode,
			collision_blanket_max_edge_length,
			want_wire,
			cam_basis,
			base_cell_size,
			is_persp,
			collision_distances,
			fov
		)
		faces = built["faces"]
		edges = built["edges"]

	# Avoid rebuilding the physics acceleration structure for identical faces.
	if faces != _blanket_faces:
		_blanket_faces = faces
		_blanket_body.global_transform = Transform3D.IDENTITY
		_blanket_shape.set_faces(faces)
		if faces.is_empty():
			_last_blanket_checksum = NAN
		elif not Engine.is_editor_hint():
			_wake_overlapping_bodies_if_changed(faces)
	collision_blanket_updated.emit(faces)

	if want_wire:
		_vis_blanket_wire_mi.global_transform = Transform3D.IDENTITY
		_vis_blanket_wire_mesh.clear_surfaces()
		if edges.size() >= 2:
			var arrays := []
			arrays.resize(Mesh.ARRAY_MAX)
			arrays[Mesh.ARRAY_VERTEX] = edges
			_vis_blanket_wire_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)


func _wake_overlapping_bodies_if_changed(faces: PackedVector3Array) -> void:
	var min_v := faces[0]
	var max_v := faces[0]
	var checksum := 0.0
	var step := maxi(faces.size() / 32, 1)
	var i := 0
	while i < faces.size():
		var v := faces[i]
		min_v = min_v.min(v)
		max_v = max_v.max(v)
		checksum += v.x * 0.31 + v.y * 1.73 + v.z * 0.59
		i += step
	var last_v := faces[faces.size() - 1]
	min_v = min_v.min(last_v)
	max_v = max_v.max(last_v)

	if not is_nan(_last_blanket_checksum) and absf(checksum - _last_blanket_checksum) < 1e-4:
		return
	_last_blanket_checksum = checksum

	var world := get_world_3d()
	if world == null or world.direct_space_state == null:
		return
	if _wake_box == null:
		_wake_box = BoxShape3D.new()
		_wake_query = PhysicsShapeQueryParameters3D.new()
		_wake_query.shape = _wake_box
		_wake_query.collide_with_bodies = true
		_wake_query.collide_with_areas = false

	var extents := (max_v - min_v) + Vector3(0.6, 1.0, 0.6)
	var center := (min_v + max_v) * 0.5
	_wake_box.size = extents
	_wake_query.transform = Transform3D(Basis.IDENTITY, center)
	_wake_query.collision_mask = collision_blanket_mask
	_wake_query.exclude = [_blanket_body.get_rid()]

	var hits := world.direct_space_state.intersect_shape(_wake_query, 32)
	for hit in hits:
		var body: Object = hit["collider"]
		if body is RigidBody3D and body.sleeping:
			body.sleeping = false

#endregion


#region Debug Visualization (GPU-Instanced MultiMesh)

func _should_visualize() -> bool:
	match Visualize:
		VISUALIZE_ALWAYS:
			return true
		VISUALIZE_EDITOR_AND_DEBUG:
			return Engine.is_editor_hint() or (is_inside_tree() and get_tree().debug_collisions_hint)
		VISUALIZE_EDITOR:
			return Engine.is_editor_hint()
		_:
			return false


func _refresh_visualization_state() -> void:
	if _should_visualize():
		if not _is_vis:
			_setup_visualization()
	else:
		if _is_vis:
			_disable_visualization()
	_update_camera_cull_mask()
	if show_collision_blanket:
		_refresh_collision_blanket_state()


func _disable_visualization() -> void:
	if is_instance_valid(_vis_root):
		_vis_root.queue_free()
	_vis_root = null
	_vis_rays_mmi = null
	_vis_endpoints_mmi = null
	_vis_hit_spheres_mmi = null
	_vis_arrow_bodies_mmi = null
	_vis_arrow_heads_mmi = null
	_vis_ray_mesh = null
	_vis_sphere_mesh = null
	_vis_hit_sphere_mesh = null
	_vis_arrow_body_mesh = null
	_vis_arrow_head_mesh = null
	_vis_pointer_mat = null
	_vis_pointer_outline_mat = null
	_vis_cone_mat = null
	_vis_cone_outline_mat = null
	_is_vis = false


func _setup_visualization() -> void:
	if _camera_3d == null:
		return
	var vis_mat := _get_shared_vis_material()

	_vis_pointer_outline_mat = StandardMaterial3D.new()
	_vis_pointer_outline_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_vis_pointer_outline_mat.cull_mode = BaseMaterial3D.CULL_FRONT
	_vis_pointer_outline_mat.albedo_color = Color.BLACK
	_vis_pointer_outline_mat.grow = true
	_vis_pointer_outline_mat.disable_fog = true
	_vis_pointer_outline_mat.disable_receive_shadows = true

	_vis_pointer_mat = StandardMaterial3D.new()
	_vis_pointer_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_vis_pointer_mat.vertex_color_use_as_albedo = true
	_vis_pointer_mat.vertex_color_is_srgb = true
	_vis_pointer_mat.disable_fog = true
	_vis_pointer_mat.disable_receive_shadows = true
	_vis_pointer_mat.next_pass = _vis_pointer_outline_mat

	if _shared_cone_outline_shader == null:
		_shared_cone_outline_shader = Shader.new()
		_shared_cone_outline_shader.code = _CONE_OUTLINE_SHADER_CODE
	_vis_cone_outline_mat = ShaderMaterial.new()
	_vis_cone_outline_mat.shader = _shared_cone_outline_shader

	_vis_cone_mat = _vis_pointer_mat.duplicate()
	_vis_cone_mat.next_pass = _vis_cone_outline_mat

	_vis_root = Node3D.new()
	_camera_3d.add_child(_vis_root)

	# Unit-height ray cylinder scaled per-instance to exact ray length.
	_vis_ray_mesh = CylinderMesh.new()
	_vis_ray_mesh.height = 1.0
	_vis_ray_mesh.radial_segments = 6
	_vis_ray_mesh.rings = 1

	_vis_sphere_mesh = SphereMesh.new()
	_vis_sphere_mesh.radial_segments = 10
	_vis_sphere_mesh.rings = 6

	_vis_hit_sphere_mesh = SphereMesh.new()
	_vis_hit_sphere_mesh.radial_segments = 10
	_vis_hit_sphere_mesh.rings = 6

	_vis_arrow_body_mesh = CylinderMesh.new()
	_vis_arrow_body_mesh.radial_segments = 6
	_vis_arrow_body_mesh.rings = 1

	_vis_arrow_head_mesh = CylinderMesh.new()
	_vis_arrow_head_mesh.top_radius = 0.0
	_vis_arrow_head_mesh.radial_segments = 4
	_vis_arrow_head_mesh.rings = 1

	_vis_rays_mmi = _make_vis_multimesh(_vis_ray_mesh, vis_mat)
	_vis_endpoints_mmi = _make_vis_multimesh(_vis_sphere_mesh, vis_mat)
	_vis_hit_spheres_mmi = _make_vis_multimesh(_vis_hit_sphere_mesh, _vis_pointer_mat)
	_vis_arrow_bodies_mmi = _make_vis_multimesh(_vis_arrow_body_mesh, _vis_pointer_mat)
	_vis_arrow_heads_mmi = _make_vis_multimesh(_vis_arrow_head_mesh, _vis_cone_mat)

	_vis_root.add_child(_vis_rays_mmi)
	_vis_root.add_child(_vis_endpoints_mmi)
	_vis_root.add_child(_vis_hit_spheres_mmi)
	_vis_root.add_child(_vis_arrow_bodies_mmi)
	_vis_root.add_child(_vis_arrow_heads_mmi)

	_is_vis = true
	_resize_visualization_multimeshes()
	_update_visualization_thickness()
	_update_visualization_layers()
	_update_visualization()


func _make_vis_multimesh(mesh_res: Mesh, mat: Material) -> MultiMeshInstance3D:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = mesh_res

	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	mmi.material_override = mat
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mmi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	mmi.extra_cull_margin = 16384.0
	return mmi


func _resize_visualization_multimeshes() -> void:
	if not _is_vis:
		return
	var count := grid_size.x * grid_size.y
	_vis_rays_mmi.multimesh.instance_count = count
	_vis_endpoints_mmi.multimesh.instance_count = count * 2
	_vis_hit_spheres_mmi.multimesh.instance_count = count
	_vis_arrow_bodies_mmi.multimesh.instance_count = count
	_vis_arrow_heads_mmi.multimesh.instance_count = count


func _update_visualization_thickness() -> void:
	if not _is_vis:
		return
	var s := Visualization_Thickness / 100.0

	_vis_sphere_mesh.radius = 0.007 * s
	_vis_sphere_mesh.height = _vis_sphere_mesh.radius * 2.0

	_vis_ray_mesh.top_radius = 0.003 * s
	_vis_ray_mesh.bottom_radius = 0.0015 * s

	_vis_hit_sphere_mesh.radius = 0.009 * s
	_vis_hit_sphere_mesh.height = _vis_hit_sphere_mesh.radius * 2.0

	var head_size := 0.04 * s
	var head_dist := 0.15 * s
	_vis_arrow_head_mesh.bottom_radius = 0.02 * s
	_vis_arrow_head_mesh.height = head_size

	var arrow_body_len := head_dist - (head_size * 0.5)
	_vis_arrow_body_mesh.top_radius = 0.003 * s
	_vis_arrow_body_mesh.bottom_radius = 0.0015 * s
	_vis_arrow_body_mesh.height = arrow_body_len

	if _vis_pointer_outline_mat != null:
		_vis_pointer_outline_mat.grow_amount = 0.0015 * s
	if _vis_cone_outline_mat != null:
		_vis_cone_outline_mat.set_shader_parameter(&"outline_width", 0.0025 * s)


func _update_visualization_layers() -> void:
	var bit := 1 << (visualization_layer - 1)
	if _vis_blanket_wire_mi != null:
		_vis_blanket_wire_mi.layers = bit
	if not _is_vis:
		return
	_vis_rays_mmi.layers = bit
	_vis_endpoints_mmi.layers = bit
	_vis_hit_spheres_mmi.layers = bit
	_vis_arrow_bodies_mmi.layers = bit
	_vis_arrow_heads_mmi.layers = bit


static func _basis_align_y(dir: Vector3) -> Basis:
	var y_axis := dir.normalized()
	var ref := Vector3.UP if absf(y_axis.dot(Vector3.UP)) < 0.999 else Vector3.RIGHT
	var x_axis := ref.cross(y_axis).normalized()
	var z_axis := x_axis.cross(y_axis).normalized()
	return Basis(x_axis, y_axis, z_axis)


func _update_visualization() -> void:
	if not _is_vis or _camera_3d == null:
		return

	var gx := grid_size.x
	var gy := grid_size.y
	var count := gx * gy
	if _vis_rays_mmi.multimesh.instance_count != count:
		_resize_visualization_multimeshes()

	var is_persp := (projection_mode == ProjectionMode.PERSPECTIVE)
	var cam_far := _camera_3d.far
	var cam_inv_xf := _camera_3d.global_transform.affine_inverse()
	var cam_inv_basis := cam_inv_xf.basis

	var s := Visualization_Thickness / 100.0
	var head_size := 0.04 * s
	var head_dist := 0.15 * s
	var arrow_body_len := head_dist - (head_size * 0.5)

	var rays_mm := _vis_rays_mmi.multimesh
	var endpoints_mm := _vis_endpoints_mmi.multimesh
	var hit_spheres_mm := _vis_hit_spheres_mmi.multimesh
	var arrow_bodies_mm := _vis_arrow_bodies_mmi.multimesh
	var arrow_heads_mm := _vis_arrow_heads_mmi.multimesh

	var zero_xf := Transform3D(Basis.from_scale(Vector3.ZERO), Vector3.ZERO)
	var has_results := collision_points.size() == count

	for ry in gy:
		for rx in gx:
			var idx := ry * gx + rx
			var endpoints := _compute_ray_view_endpoints(
				rx, ry, grid_size, is_persp, sensor_size, fov, cam_far
			)
			var start_local := endpoints[0]
			var end_local := endpoints[1]
			var hit := has_results and collision_hits[idx] != 0
			var col := ray_hit_color if hit else ray_color

			# Ray cylinder from start_local to end_local (CylinderMesh top is +Y -> start_local, bottom is -Y -> end_local).
			var ray_vec := start_local - end_local
			var ray_len := maxf(ray_vec.length(), 0.0001)
			var ray_basis := _basis_align_y(ray_vec).scaled_local(Vector3(1.0, ray_len, 1.0))
			var ray_mid := (start_local + end_local) * 0.5
			rays_mm.set_instance_transform(idx, Transform3D(ray_basis, ray_mid))
			rays_mm.set_instance_color(idx, col)

			# Start and end spheres.
			endpoints_mm.set_instance_transform(idx * 2, Transform3D(Basis.IDENTITY, start_local))
			endpoints_mm.set_instance_color(idx * 2, col)
			endpoints_mm.set_instance_transform(idx * 2 + 1, Transform3D(Basis.IDENTITY, end_local))
			endpoints_mm.set_instance_color(idx * 2 + 1, col)

			# Normal arrow (only shown on hit for multi-ray grids; for 1x1 also shown at ray tip like original).
			var draw_arrow := show_normal_arrows and (hit or count == 1)
			if draw_arrow:
				var hit_local := (cam_inv_xf * collision_points[idx]) if (has_results and hit) else end_local
				var arrow_dir_local: Vector3
				if hit and has_results and collision_normals[idx].length_squared() > 1e-6:
					arrow_dir_local = (cam_inv_basis * collision_normals[idx]).normalized()
				else:
					arrow_dir_local = (end_local - start_local).normalized()

				var ptr_col := collision_colors[idx] if (pointer_use_hit_color and hit and has_results) else pointer_color
				var arrow_basis := _basis_align_y(arrow_dir_local)
				hit_spheres_mm.set_instance_transform(idx, Transform3D(Basis.IDENTITY, hit_local))
				hit_spheres_mm.set_instance_color(idx, ptr_col)

				arrow_bodies_mm.set_instance_transform(
					idx,
					Transform3D(arrow_basis, hit_local + arrow_dir_local * (arrow_body_len * 0.5))
				)
				arrow_bodies_mm.set_instance_color(idx, ptr_col)

				arrow_heads_mm.set_instance_transform(
					idx,
					Transform3D(arrow_basis, hit_local + arrow_dir_local * head_dist)
				)
				arrow_heads_mm.set_instance_color(idx, ptr_col)
			else:
				hit_spheres_mm.set_instance_transform(idx, zero_xf)
				arrow_bodies_mm.set_instance_transform(idx, zero_xf)
				arrow_heads_mm.set_instance_transform(idx, zero_xf)

#endregion
