@tool
class_name ProximitySensorCompositorEffect
extends CompositorEffect
## GPU compute CompositorEffect for ProximitySensor (Forward+ and Forward Mobile).
## Supports both single-ray (1x1) and tiled multi-ray grids (WxH) in a single render pass,
## outputting 48 bytes per ray into a storage buffer with non-blocking async readback.

const BYTES_PER_RAY: int = 48 # 3 x vec4 (12 float32)
const FLOATS_PER_RAY: int = 12
const _PUSH_CONSTANT_SIZE: int = 96

const _COMPUTE_SHADER_SRC: String = """#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D depth_tex;
layout(set = 0, binding = 1) uniform sampler2D color_tex;
layout(set = 0, binding = 2) uniform sampler2D normal_roughness_tex;

struct RayOutput {
	vec4 view_pos_and_hit;     // xyz = view-space position (hit or far tip), w = hit (1.0 or 0.0)
	vec4 view_normal_and_dist; // xyz = view-space normal, w = distance from ray origin
	vec4 linear_color;         // rgb = linear scene color, a = roughness
};

layout(set = 0, binding = 3, std430) restrict writeonly buffer SensorOutput {
	RayOutput rays[];
} out_data;

layout(push_constant, std430) uniform Params {
	mat4 inv_proj;
	ivec2 vp_size;
	ivec2 grid_size;
	int flags; // bit 0: has_normal_roughness, bit 1: force_depth_normal, bit 2: is_perspective
	float cam_near;
	float pad0;
	float pad1;
} params;

vec3 view_pos_at_depth(ivec2 px, float d) {
	vec2 uv = (vec2(px) + 0.5) / vec2(params.vp_size);
	vec4 clip = vec4(uv * 2.0 - 1.0, d, 1.0);
	vec4 view = params.inv_proj * clip;
	return view.xyz / view.w;
}

vec3 view_pos_at(ivec2 px) {
	float d = texelFetch(depth_tex, px, 0).r;
	return view_pos_at_depth(px, d);
}

vec3 reconstruct_view_normal(ivec2 center, float d_c, vec3 vp_c) {
	ivec2 max_px = params.vp_size - ivec2(1);
	ivec2 px_r = min(center + ivec2(1, 0), max_px);
	ivec2 px_l = max(center - ivec2(1, 0), ivec2(0));
	// Pixel y decreases upward (+Y in view space), increases downward (-Y in view space).
	ivec2 px_u = max(center - ivec2(0, 1), ivec2(0));
	ivec2 px_d = min(center + ivec2(0, 1), max_px);

	float d_r = texelFetch(depth_tex, px_r, 0).r;
	float d_l = texelFetch(depth_tex, px_l, 0).r;
	float d_u = texelFetch(depth_tex, px_u, 0).r;
	float d_d = texelFetch(depth_tex, px_d, 0).r;

	bool hit_r = px_r.x != center.x && d_r > 0.0;
	bool hit_l = px_l.x != center.x && d_l > 0.0;
	bool hit_u = px_u.y != center.y && d_u > 0.0;
	bool hit_d = px_d.y != center.y && d_d > 0.0;

	vec3 dx;
	if (hit_r && (!hit_l || abs(d_r - d_c) <= abs(d_l - d_c))) {
		dx = view_pos_at_depth(px_r, d_r) - vp_c;
	} else if (hit_l) {
		dx = vp_c - view_pos_at_depth(px_l, d_l);
	} else {
		dx = vec3(1.0, 0.0, 0.0);
	}

	vec3 dy;
	if (hit_u && (!hit_d || abs(d_u - d_c) <= abs(d_d - d_c))) {
		dy = view_pos_at_depth(px_u, d_u) - vp_c;
	} else if (hit_d) {
		dy = vp_c - view_pos_at_depth(px_d, d_d);
	} else {
		dy = vec3(0.0, 1.0, 0.0);
	}

	vec3 c_n = cross(dx, dy);
	float len2 = dot(c_n, c_n);
	if (len2 <= 1e-16) {
		return vec3(0.0, 0.0, 1.0);
	}
	vec3 n = c_n * inversesqrt(len2);
	return n.z < 0.0 ? -n : n;
}

void main() {
	ivec2 ray_coord = ivec2(gl_GlobalInvocationID.xy);
	if (ray_coord.x >= params.grid_size.x || ray_coord.y >= params.grid_size.y) {
		return;
	}

	int ray_idx = ray_coord.y * params.grid_size.x + ray_coord.x;
	ivec2 center = clamp(ray_coord * 3 + ivec2(1, 1), ivec2(0), params.vp_size - ivec2(1));

	float raw_d = texelFetch(depth_tex, center, 0).r;
	// Godot 4.3+ Forward+ and Mobile always use Reversed-Z: sky/background is exact 0.0.
	bool hit = raw_d > 0.0;
	bool is_perspective = (params.flags & 4) != 0;

	vec3 vp_c = view_pos_at_depth(center, hit ? raw_d : 0.0);
	float dist = is_perspective ? length(vp_c) : max(-vp_c.z - params.cam_near, 0.0);

	vec3 view_normal = vec3(0.0, 0.0, 1.0);
	float roughness = 0.0;
	if (hit) {
		bool has_nr = (params.flags & 1) != 0;
		bool force_depth = (params.flags & 2) != 0;
		if (has_nr && !force_depth) {
			vec4 nr = texelFetch(normal_roughness_tex, center, 0);
			// Forward+ stores normals in UNORM8 where 0.0 maps to 127/255 (127.5 truncated to 127).
			// Mapping [0..254] -> [-1..+1] centered at 127 eliminates the -1/255 lean on flat surfaces.
			vec3 unpacked = clamp((nr.xyz * 255.0 - 127.0) / 127.0, vec3(-1.0), vec3(1.0));
			float len2 = dot(unpacked, unpacked);
			if (len2 > 1e-6) {
				view_normal = unpacked * inversesqrt(len2);
				roughness = nr.w > 0.5 ? (1.0 - nr.w) / (127.0 / 255.0) : nr.w / (127.0 / 255.0);
			} else {
				view_normal = reconstruct_view_normal(center, raw_d, vp_c);
			}
		} else {
			view_normal = reconstruct_view_normal(center, raw_d, vp_c);
		}
	}

	vec4 col = hit ? texelFetch(color_tex, center, 0) : vec4(0.0, 0.0, 0.0, 1.0);

	out_data.rays[ray_idx].view_pos_and_hit = vec4(vp_c, hit ? 1.0 : 0.0);
	out_data.rays[ray_idx].view_normal_and_dist = vec4(view_normal, dist);
	out_data.rays[ray_idx].linear_color = vec4(col.rgb, roughness);
}
"""

# Shared GPU compute pipeline across all ProximitySensor instances.
static var _shared_shader: RID
static var _shared_pipeline: RID
static var _shared_sampler: RID
static var _shared_ref_count: int = 0

var result_callback: Callable
var async_readback: bool = true
var grid_size: Vector2i = Vector2i.ONE
var is_perspective: bool = false
var cam_near: float = 0.005
var force_depth_normal: bool = false:
	set(value):
		force_depth_normal = value
		needs_normal_roughness = not force_depth_normal

var _rd: RenderingDevice
var _out_buffer: RID
var _buffer_ray_count: int = 0
var _owns_shared_ref: bool = false
var _disposed: bool = false
var _readback_in_flight: bool = false
var _force_next_readback: bool = false
var _push_constants: PackedByteArray = PackedByteArray()
var _u_depth: RDUniform
var _u_color: RDUniform
var _u_nr: RDUniform
var _u_out: RDUniform
var _uniforms: Array[RDUniform] = []


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	needs_normal_roughness = true
	_push_constants.resize(_PUSH_CONSTANT_SIZE)
	_u_depth = RDUniform.new()
	_u_depth.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	_u_depth.binding = 0
	_u_color = RDUniform.new()
	_u_color.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	_u_color.binding = 1
	_u_nr = RDUniform.new()
	_u_nr.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	_u_nr.binding = 2
	_u_out = RDUniform.new()
	_u_out.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	_u_out.binding = 3
	_uniforms = [_u_depth, _u_color, _u_nr, _u_out]
	_rd = RenderingServer.get_rendering_device()


func request_priority_readback() -> void:
	_force_next_readback = true


func dispose() -> void:
	if _disposed:
		return
	_disposed = true
	enabled = false
	result_callback = Callable()
	var buf := _out_buffer
	_out_buffer = RID()
	_buffer_ray_count = 0
	var owned := _owns_shared_ref
	_owns_shared_ref = false
	if _rd != null and (buf.is_valid() or owned):
		RenderingServer.call_on_render_thread(_free_rd_resources.bind(_rd, buf, owned))


static func _free_rd_resources(rd: RenderingDevice, buf: RID, release_shared: bool) -> void:
	if rd == null:
		return
	if buf.is_valid():
		rd.free_rid(buf)
	if release_shared:
		_shared_ref_count = maxi(_shared_ref_count - 1, 0)
		if _shared_ref_count == 0:
			if _shared_pipeline.is_valid():
				rd.free_rid(_shared_pipeline)
				_shared_pipeline = RID()
			if _shared_shader.is_valid():
				rd.free_rid(_shared_shader)
				_shared_shader = RID()
			if _shared_sampler.is_valid():
				rd.free_rid(_shared_sampler)
				_shared_sampler = RID()


func _ensure_resources_on_render_thread(ray_count: int) -> bool:
	if _rd == null:
		return false
	if not _owns_shared_ref:
		if not _shared_shader.is_valid():
			var src := RDShaderSource.new()
			src.source_compute = _COMPUTE_SHADER_SRC
			var spirv := _rd.shader_compile_spirv_from_source(src)
			if spirv.compile_error_compute != "":
				push_error("ProximitySensor compute shader compile error: " + spirv.compile_error_compute)
				return false
			_shared_shader = _rd.shader_create_from_spirv(spirv)
			if not _shared_shader.is_valid():
				return false
			_shared_pipeline = _rd.compute_pipeline_create(_shared_shader)
			var sampler_state := RDSamplerState.new()
			sampler_state.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
			sampler_state.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
			_shared_sampler = _rd.sampler_create(sampler_state)
		_shared_ref_count += 1
		_owns_shared_ref = true

	if not _out_buffer.is_valid() or _buffer_ray_count != ray_count:
		if _out_buffer.is_valid():
			_rd.free_rid(_out_buffer)
		var byte_size := ray_count * BYTES_PER_RAY
		var init_bytes := PackedByteArray()
		init_bytes.resize(byte_size)
		_out_buffer = _rd.storage_buffer_create(byte_size, init_bytes)
		_buffer_ray_count = ray_count

	return _shared_pipeline.is_valid() and _shared_sampler.is_valid() and _out_buffer.is_valid()


func _render_callback(_effect_callback_type: int, render_data: RenderData) -> void:
	if _disposed or _rd == null:
		return

	var rsb := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var rsd := render_data.get_render_scene_data()
	if rsb == null or rsd == null:
		return

	var sz := rsb.get_internal_size()
	# Derive the active grid size from viewport dimensions (3x3 tile per ray) to stay exact during resizes.
	var active_grid := Vector2i(maxi(sz.x / 3, 1), maxi(sz.y / 3, 1))
	var ray_count := active_grid.x * active_grid.y
	if not _ensure_resources_on_render_thread(ray_count):
		return

	var depth_tex := rsb.get_depth_layer(0)
	var color_tex := rsb.get_color_layer(0)
	if not depth_tex.is_valid() or not color_tex.is_valid():
		return

	var has_nr := (not force_depth_normal) and rsb.has_texture(&"forward_clustered", &"normal_roughness")
	var nr_tex := rsb.get_texture(&"forward_clustered", &"normal_roughness") if has_nr else color_tex

	_u_depth.clear_ids()
	_u_depth.add_id(_shared_sampler)
	_u_depth.add_id(depth_tex)

	_u_color.clear_ids()
	_u_color.add_id(_shared_sampler)
	_u_color.add_id(color_tex)

	_u_nr.clear_ids()
	_u_nr.add_id(_shared_sampler)
	_u_nr.add_id(nr_tex)

	_u_out.clear_ids()
	_u_out.add_id(_out_buffer)

	var uniform_set := UniformSetCacheRD.get_cache(_shared_shader, 0, _uniforms)
	if not uniform_set.is_valid():
		return

	var cam_projection := rsd.get_cam_projection()
	var inv_proj := cam_projection.inverse()
	var cam_transform := rsd.get_cam_transform()
	var persp := is_perspective

	var offset: int = 0
	for col_i in 4:
		var col: Vector4 = inv_proj[col_i]
		_push_constants.encode_float(offset, col.x); offset += 4
		_push_constants.encode_float(offset, col.y); offset += 4
		_push_constants.encode_float(offset, col.z); offset += 4
		_push_constants.encode_float(offset, col.w); offset += 4
	_push_constants.encode_s32(64, sz.x)
	_push_constants.encode_s32(68, sz.y)
	_push_constants.encode_s32(72, active_grid.x)
	_push_constants.encode_s32(76, active_grid.y)
	var flags: int = (1 if has_nr else 0) | (2 if force_depth_normal else 0) | (4 if persp else 0)
	_push_constants.encode_s32(80, flags)
	_push_constants.encode_float(84, cam_near)
	_push_constants.encode_float(88, 0.0)
	_push_constants.encode_float(92, 0.0)

	var groups_x := (active_grid.x + 7) >> 3
	var groups_y := (active_grid.y + 7) >> 3

	var compute_list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(compute_list, _shared_pipeline)
	_rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
	_rd.compute_list_set_push_constant(compute_list, _push_constants, _push_constants.size())
	_rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	_rd.compute_list_end()

	if not async_readback:
		var sync_bytes := _rd.buffer_get_data(_out_buffer)
		_force_next_readback = false
		if not _disposed and result_callback.is_valid():
			result_callback.call_deferred(sync_bytes, cam_transform, active_grid, persp)
	elif not _readback_in_flight or _force_next_readback:
		_readback_in_flight = true
		_force_next_readback = false
		_rd.buffer_get_data_async(_out_buffer, _on_async_readback.bind(cam_transform, active_grid, persp))


func _on_async_readback(bytes: PackedByteArray, cam_transform: Transform3D, active_grid: Vector2i, persp: bool) -> void:
	_readback_in_flight = false
	var expected_bytes := active_grid.x * active_grid.y * BYTES_PER_RAY
	if _disposed or bytes.size() < expected_bytes:
		return
	if result_callback.is_valid():
		result_callback.call_deferred(bytes, cam_transform, active_grid, persp)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and not _disposed:
		_disposed = true
		var buf := _out_buffer
		_out_buffer = RID()
		_buffer_ray_count = 0
		var owned := _owns_shared_ref
		_owns_shared_ref = false
		if _rd != null and (buf.is_valid() or owned):
			RenderingServer.call_on_render_thread(_free_rd_resources.bind(_rd, buf, owned))
