@tool
class_name ProximitySensorCompositorEffect
extends CompositorEffect
## Dual-pass GPU compute CompositorEffect for ProximitySensor (Forward+ and Forward Mobile).
##
## Pass 1 (Ray Extraction): Samples depth, color, and normal_roughness for all WxH tiled rays
## in parallel, transforms positions/normals to world space, converts linear color to sRGB,
## and writes tightly packed Struct-of-Arrays slices ready for zero-loop C++ unpacking.
##
## Pass 2 (GPU Collision Blanket, optional): Runs right after Pass 1 with a GPU barrier to build
## and atomically compact the entire watertight PER_VERTEX (Triangle) or PER_FACE (Square)
## ConcavePolygonShape3D faces (and optional wireframe edges) directly on the GPU.

const _UBO_SIZE: int = 208 # 13 x 16 bytes (std140)
const _HEADER_WORDS: int = 4 # [tri_count, edge_vert_count, pad, pad]

const _RAY_COMPUTE_SRC: String = """#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D depth_tex;
layout(set = 0, binding = 1) uniform sampler2D color_tex;
layout(set = 0, binding = 2) uniform sampler2D normal_roughness_tex;

layout(set = 0, binding = 3, std430) buffer SensorOutput {
	uint data[];
} out_buf;

layout(set = 0, binding = 4, std140) uniform SensorParams {
	mat4 inv_proj;
	mat4 cam_transform;
	ivec4 grid_info;   // x=vp_w, y=vp_h, z=grid_w, w=grid_h
	ivec4 mode_info;   // x=flags, y=max_tris, z=max_edge_verts, w=pad
	ivec4 offsets0;    // x=off_pts, y=off_nrm, z=off_col, w=off_dist (in 32-bit words)
	ivec4 offsets1;    // x=off_hits, y=off_faces, z=off_edges, w=pad (in 32-bit words)
	vec4 scalar_params;// x=cam_near, y=max_edge_sq, z=base_cell_size, w=persp_cell_factor
} u;

vec3 view_pos_at_depth(ivec2 px, float d) {
	vec2 uv = (vec2(px) + 0.5) / vec2(u.grid_info.xy);
	vec4 clip = vec4(uv * 2.0 - 1.0, d, 1.0);
	vec4 view = u.inv_proj * clip;
	return view.xyz / view.w;
}

vec3 reconstruct_view_normal(ivec2 center, float d_c, vec3 vp_c) {
	ivec2 max_px = u.grid_info.xy - ivec2(1);
	ivec2 px_r = min(center + ivec2(1, 0), max_px);
	ivec2 px_l = max(center - ivec2(1, 0), ivec2(0));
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

float linear_to_srgb_ch(float c) {
	c = clamp(c, 0.0, 1.0);
	return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

vec3 linear_to_srgb(vec3 c) {
	return vec3(linear_to_srgb_ch(c.r), linear_to_srgb_ch(c.g), linear_to_srgb_ch(c.b));
}

void main() {
	ivec2 ray_coord = ivec2(gl_GlobalInvocationID.xy);
	if (ray_coord.x >= u.grid_info.z || ray_coord.y >= u.grid_info.w) {
		return;
	}

	int ray_idx = ray_coord.y * u.grid_info.z + ray_coord.x;
	ivec2 center = clamp(ray_coord * 3 + ivec2(1, 1), ivec2(0), u.grid_info.xy - ivec2(1));

	float raw_d = texelFetch(depth_tex, center, 0).r;
	bool hit = raw_d > 0.0; // Reversed-Z in Godot 4.3+ Forward+/Mobile: sky is exact 0.0.
	int flags = u.mode_info.x;
	bool is_perspective = (flags & 4) != 0;

	vec3 vp_c = view_pos_at_depth(center, hit ? raw_d : 0.0);
	float dist = is_perspective ? length(vp_c) : max(-vp_c.z - u.scalar_params.x, 0.0);
	vec3 world_pos = (u.cam_transform * vec4(vp_c, 1.0)).xyz;

	vec3 world_normal = vec3(0.0);
	vec4 srgb_col = vec4(0.0, 0.0, 0.0, 1.0);

	if (hit) {
		bool has_nr = (flags & 1) != 0;
		bool force_depth = (flags & 2) != 0;
		vec3 view_normal = vec3(0.0, 0.0, 1.0);
		if (has_nr && !force_depth) {
			vec4 nr = texelFetch(normal_roughness_tex, center, 0);
			// Either of the two central UNORM8 codes may represent zero.
			vec3 centered = nr.xyz * 255.0 - 127.5;
			vec3 unpacked = sign(centered) * max(abs(centered) - 0.5, vec3(0.0)) / 127.0;
			float len2 = dot(unpacked, unpacked);
			if (len2 > 1e-6) {
				view_normal = unpacked * inversesqrt(len2);
			} else {
				view_normal = reconstruct_view_normal(center, raw_d, vp_c);
			}
		} else {
			view_normal = reconstruct_view_normal(center, raw_d, vp_c);
		}
		world_normal = normalize(mat3(u.cam_transform) * view_normal);
		vec3 lin_col = texelFetch(color_tex, center, 0).rgb;
		srgb_col = vec4(linear_to_srgb(lin_col), 1.0);

		// Pack hit byte (little-endian: byte `ray_idx` inside word `ray_idx >> 2`).
		int hit_word = u.offsets1.x + (ray_idx >> 2);
		uint bit_shift = uint((ray_idx & 3) * 8);
		atomicOr(out_buf.data[hit_word], 1u << bit_shift);
	}

	int p_off = u.offsets0.x + ray_idx * 3;
	out_buf.data[p_off + 0] = floatBitsToUint(world_pos.x);
	out_buf.data[p_off + 1] = floatBitsToUint(world_pos.y);
	out_buf.data[p_off + 2] = floatBitsToUint(world_pos.z);

	int n_off = u.offsets0.y + ray_idx * 3;
	out_buf.data[n_off + 0] = floatBitsToUint(world_normal.x);
	out_buf.data[n_off + 1] = floatBitsToUint(world_normal.y);
	out_buf.data[n_off + 2] = floatBitsToUint(world_normal.z);

	int c_off = u.offsets0.z + ray_idx * 4;
	out_buf.data[c_off + 0] = floatBitsToUint(srgb_col.r);
	out_buf.data[c_off + 1] = floatBitsToUint(srgb_col.g);
	out_buf.data[c_off + 2] = floatBitsToUint(srgb_col.b);
	out_buf.data[c_off + 3] = floatBitsToUint(srgb_col.a);

	out_buf.data[u.offsets0.w + ray_idx] = floatBitsToUint(dist);
}
"""

const _BLANKET_COMPUTE_SRC: String = """#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 3, std430) buffer SensorOutput {
	uint data[];
} out_buf;

layout(set = 0, binding = 4, std140) uniform SensorParams {
	mat4 inv_proj;
	mat4 cam_transform;
	ivec4 grid_info;   // x=vp_w, y=vp_h, z=grid_w, w=grid_h
	ivec4 mode_info;   // x=flags, y=max_tris, z=max_edge_verts, w=pad
	ivec4 offsets0;    // x=off_pts, y=off_nrm, z=off_col, w=off_dist
	ivec4 offsets1;    // x=off_hits, y=off_faces, z=off_edges, w=pad
	vec4 scalar_params;// x=cam_near, y=max_edge_sq, z=base_cell_size, w=persp_cell_factor
} u;

const float PHONG_BLEND = 0.5;

bool read_hit(int idx) {
	uint word = out_buf.data[u.offsets1.x + (idx >> 2)];
	return ((word >> uint((idx & 3) * 8)) & 255u) != 0u;
}

vec3 read_point(int idx) {
	int off = u.offsets0.x + idx * 3;
	return vec3(
		uintBitsToFloat(out_buf.data[off + 0]),
		uintBitsToFloat(out_buf.data[off + 1]),
		uintBitsToFloat(out_buf.data[off + 2])
	);
}

vec3 read_normal(int idx) {
	int off = u.offsets0.y + idx * 3;
	return vec3(
		uintBitsToFloat(out_buf.data[off + 0]),
		uintBitsToFloat(out_buf.data[off + 1]),
		uintBitsToFloat(out_buf.data[off + 2])
	);
}

vec3 project_onto_plane(vec3 q, vec3 p, vec3 n) {
	float len2 = dot(n, n);
	if (len2 < 1e-6) {
		return q;
	}
	return q - n * dot(q - p, n);
}

void emit_edge(vec3 a, vec3 b) {
	uint max_verts = uint(u.mode_info.z);
	if (max_verts < 2u) {
		return;
	}
	uint slot = atomicAdd(out_buf.data[1], 2u);
	if (slot + 2u > max_verts) {
		return;
	}
	int off = u.offsets1.z + int(slot) * 3;
	out_buf.data[off + 0] = floatBitsToUint(a.x);
	out_buf.data[off + 1] = floatBitsToUint(a.y);
	out_buf.data[off + 2] = floatBitsToUint(a.z);
	out_buf.data[off + 3] = floatBitsToUint(b.x);
	out_buf.data[off + 4] = floatBitsToUint(b.y);
	out_buf.data[off + 5] = floatBitsToUint(b.z);
}

bool emit_triangle(vec3 a, vec3 b, vec3 c, vec3 ref_normal, float max_edge_sq) {
	if (max_edge_sq > 0.0) {
		vec3 ab = b - a;
		vec3 bc = c - b;
		vec3 ca = a - c;
		if (dot(ab, ab) > max_edge_sq || dot(bc, bc) > max_edge_sq || dot(ca, ca) > max_edge_sq) {
			return false;
		}
	}
	// Godot/Jolt ConcavePolygonShape3D CW front face: outward normal = cross(c - a, b - a).
	vec3 outward = cross(c - a, b - a);
	if (dot(outward, outward) <= 1e-12 * dot(c - a, c - a) * dot(b - a, b - a)) {
		return false;
	}
	uint slot = atomicAdd(out_buf.data[0], 1u);
	if (slot >= uint(u.mode_info.y)) {
		return false;
	}
	vec3 v1 = b;
	vec3 v2 = c;
	if (dot(outward, ref_normal) < 0.0) {
		v1 = c;
		v2 = b;
	}
	int off = u.offsets1.y + int(slot) * 9;
	out_buf.data[off + 0] = floatBitsToUint(a.x);
	out_buf.data[off + 1] = floatBitsToUint(a.y);
	out_buf.data[off + 2] = floatBitsToUint(a.z);
	out_buf.data[off + 3] = floatBitsToUint(v1.x);
	out_buf.data[off + 4] = floatBitsToUint(v1.y);
	out_buf.data[off + 5] = floatBitsToUint(v1.z);
	out_buf.data[off + 6] = floatBitsToUint(v2.x);
	out_buf.data[off + 7] = floatBitsToUint(v2.y);
	out_buf.data[off + 8] = floatBitsToUint(v2.z);
	return true;
}

vec3 avg_normal3(vec3 n0, vec3 n1, vec3 n2, vec3 fallback) {
	vec3 s = n0 + n1 + n2;
	float l2 = dot(s, s);
	return l2 > 1e-6 ? s * inversesqrt(l2) : fallback;
}

vec3 avg_normal4(vec3 n0, vec3 n1, vec3 n2, vec3 n3, vec3 fallback) {
	vec3 s = n0 + n1 + n2 + n3;
	float l2 = dot(s, s);
	return l2 > 1e-6 ? s * inversesqrt(l2) : fallback;
}

// An 8x8 workgroup touches at most 9x9 distinct corners.
shared vec3 corners[81];

// Computes the exact shared corner (cx, cy) for PER_FACE connected square tiles by averaging
// the tangent-plane projections of all up to 4 neighboring hitting tiles touching (cx, cy).
vec3 compute_shared_corner(int cx, int cy, int gx, int gy, vec3 s_right, vec3 s_up, vec3 ray_dir, vec3 fallback, bool is_persp) {
	vec3 t_sum = vec3(0.0);
	vec3 c_sum = vec3(0.0);
	int cnt = 0;

	for (int dy = -1; dy <= 0; dy++) {
		int ty = cy + dy;
		if (ty < 0 || ty >= gy) {
			continue;
		}
		for (int dx = -1; dx <= 0; dx++) {
			int tx = cx + dx;
			if (tx < 0 || tx >= gx) {
				continue;
			}
			int tidx = ty * gx + tx;
			if (!read_hit(tidx)) {
				continue;
			}
			vec3 p = read_point(tidx);
			vec3 n = read_normal(tidx);
			float nl2 = dot(n, n);
			n = nl2 > 1e-6 ? n * inversesqrt(nl2) : fallback;

			float denom = dot(ray_dir, n);
			float safe_denom = abs(denom) >= 0.3 ? denom : (denom <= 0.0 ? -0.3 : 0.3);

			// Perspective pitch depends on axial depth, not the longer off-axis ray.
			float axial_depth = dot(p - u.cam_transform[3].xyz, ray_dir);
			float half_size = 0.5 * (is_persp ? axial_depth * u.scalar_params.w : u.scalar_params.z);

			// Corner offset relative to tile (tx, ty) center:
			// dx == -1 means corner is on the +right side of tile; dy == -1 means -up (bottom) side.
			float sx = (dx == -1) ? half_size : -half_size;
			float sy = (dy == -1) ? -half_size : half_size;
			vec3 delta = s_right * sx + s_up * sy;
			vec3 corner = p + delta - ray_dir * (dot(delta, n) / safe_denom);

			t_sum += corner;
			c_sum += p;
			cnt += 1;
		}
	}

	if (cnt == 0) {
		return vec3(0.0);
	}
	float inv = 1.0 / float(cnt);
	vec3 t_avg = t_sum * inv;
	if (cnt == 4) {
		vec3 c_avg = c_sum * inv;
		return mix(c_avg, t_avg, PHONG_BLEND);
	}
	return t_avg;
}

void main() {
	int gx = u.grid_info.z;
	int gy = u.grid_info.w;
	int x = int(gl_GlobalInvocationID.x);
	int y = int(gl_GlobalInvocationID.y);

	int flags = u.mode_info.x;
	bool is_persp = (flags & 4) != 0;
	bool per_face = (flags & 8) != 0;
	bool collect_edges = (flags & 16) != 0;
	float max_edge_sq = u.scalar_params.y;

	vec3 s_right = normalize(u.cam_transform[0].xyz);
	vec3 s_up = normalize(u.cam_transform[1].xyz);
	vec3 ray_dir = normalize(-u.cam_transform[2].xyz);
	vec3 fallback = -ray_dir;

	if (per_face) {
		// All lanes participate, including padded lanes along the grid boundary.
		// Keep the projection and summation order identical at workgroup seams.
		ivec2 base = ivec2(gl_WorkGroupID.xy) * 8;
		int width = min(gx - base.x, 8) + 1;
		int height = min(gy - base.y, 8) + 1;
		for (int i = int(gl_LocalInvocationIndex); i < width * height; i += 64) {
			corners[i] = compute_shared_corner(base.x + i % width, base.y + i / width,
				gx, gy, s_right, s_up, ray_dir, fallback, is_persp);
		}
		barrier();
		if (x >= gx || y >= gy) {
			return;
		}
		int idx = y * gx + x;
		if (!read_hit(idx)) {
			return;
		}
		vec3 p = read_point(idx);
		vec3 n = read_normal(idx);
		float nl2 = dot(n, n);
		n = nl2 > 1e-6 ? n * inversesqrt(nl2) : fallback;

		int corner = int(gl_LocalInvocationID.y) * width + int(gl_LocalInvocationID.x);
		vec3 v00 = corners[corner];
		vec3 v10 = corners[corner + 1];
		vec3 v11 = corners[corner + width + 1];
		vec3 v01 = corners[corner + width];

		bool ok0 = emit_triangle(p, v00, v10, n, max_edge_sq);
		bool ok1 = emit_triangle(p, v10, v11, n, max_edge_sq);
		bool ok2 = emit_triangle(p, v11, v01, n, max_edge_sq);
		bool ok3 = emit_triangle(p, v01, v00, n, max_edge_sq);

		if (collect_edges) {
			if (ok0) emit_edge(v00, v10);
			if (ok1) emit_edge(v10, v11);
			if (ok2) emit_edge(v11, v01);
			if (ok3) emit_edge(v01, v00);
		}
		return;
	}

	// PER_VERTEX (Normal-curved watertight Triangle blanket)
	if (x >= gx - 1 || y >= gy - 1) {
		return;
	}
	int row0 = y * gx;
	int row1 = (y + 1) * gx;
	int i00 = row0 + x;
	int i10 = row0 + x + 1;
	int i01 = row1 + x;
	int i11 = row1 + x + 1;

	bool h00 = read_hit(i00);
	bool h10 = read_hit(i10);
	bool h01 = read_hit(i01);
	bool h11 = read_hit(i11);
	int hit_sum = int(h00) + int(h10) + int(h01) + int(h11);
	if (hit_sum < 3) {
		return;
	}

	vec3 p00 = read_point(i00);
	vec3 p10 = read_point(i10);
	vec3 p01 = read_point(i01);
	vec3 p11 = read_point(i11);

	vec3 n00 = read_normal(i00);
	vec3 n10 = read_normal(i10);
	vec3 n01 = read_normal(i01);
	vec3 n11 = read_normal(i11);

	if (hit_sum == 4) {
		vec3 mid = (p00 + p10 + p01 + p11) * 0.25;
		vec3 proj_mid = (
			project_onto_plane(mid, p00, n00)
			+ project_onto_plane(mid, p10, n10)
			+ project_onto_plane(mid, p01, n01)
			+ project_onto_plane(mid, p11, n11)
		) * 0.25;
		vec3 center = mix(mid, proj_mid, PHONG_BLEND);
		vec3 rn = avg_normal4(n00, n10, n01, n11, fallback);

		bool ok_t = emit_triangle(p00, p10, center, rn, max_edge_sq);
		bool ok_r = emit_triangle(p10, p11, center, rn, max_edge_sq);
		bool ok_b = emit_triangle(p11, p01, center, rn, max_edge_sq);
		bool ok_l = emit_triangle(p01, p00, center, rn, max_edge_sq);

		if (collect_edges) {
			if (ok_t) emit_edge(p00, p10);
			if (ok_r) emit_edge(p10, p11);
			if (ok_b) emit_edge(p11, p01);
			if (ok_l) emit_edge(p01, p00);
			if (ok_t || ok_l) emit_edge(p00, center);
			if (ok_t || ok_r) emit_edge(p10, center);
			if (ok_r || ok_b) emit_edge(p11, center);
			if (ok_b || ok_l) emit_edge(p01, center);
		}
	} else {
		vec3 a, b, c, rn;
		if (!h00) {
			a = p10; b = p11; c = p01; rn = avg_normal3(n10, n11, n01, fallback);
		} else if (!h10) {
			a = p00; b = p11; c = p01; rn = avg_normal3(n00, n11, n01, fallback);
		} else if (!h01) {
			a = p00; b = p10; c = p11; rn = avg_normal3(n00, n10, n11, fallback);
		} else {
			a = p00; b = p10; c = p01; rn = avg_normal3(n00, n10, n01, fallback);
		}
		if (emit_triangle(a, b, c, rn, max_edge_sq) && collect_edges) {
			emit_edge(a, b);
			emit_edge(b, c);
			emit_edge(c, a);
		}
	}
}
"""

# Shared GPU compute pipelines across all ProximitySensor instances.
static var _shared_ray_shader: RID
static var _shared_ray_pipeline: RID
static var _shared_blanket_shader: RID
static var _shared_blanket_pipeline: RID
static var _shared_sampler: RID
static var _shared_ref_count: int = 0

var result_callback: Callable
var _rd: RenderingDevice
var _out_buffer: RID
var _params_ubo: RID
var _out_buffer_bytes: int = 0
var _owns_shared_ref: bool = false
var _disposed: bool = false
# A submission is immutable once passed to the render thread.
var _submission: Dictionary = {}
var _ubo_bytes: PackedByteArray = PackedByteArray()

var _u_depth: RDUniform
var _u_color: RDUniform
var _u_nr: RDUniform
var _u_out: RDUniform
var _u_params: RDUniform
var _ray_uniforms: Array[RDUniform] = []
var _blanket_uniforms: Array[RDUniform] = []


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	needs_normal_roughness = true
	_ubo_bytes.resize(_UBO_SIZE)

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
	_u_params = RDUniform.new()
	_u_params.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	_u_params.binding = 4

	_ray_uniforms = [_u_depth, _u_color, _u_nr, _u_out, _u_params]
	_blanket_uniforms = [_u_out, _u_params]
	_rd = RenderingServer.get_rendering_device()


func submit(stamp: Dictionary) -> void:
	# Multiple UPDATE_ONCE requests in one frame render only the newest pose.
	_submission = stamp


func dispose() -> void:
	if _disposed:
		return
	_disposed = true
	enabled = false
	result_callback = Callable()
	var buf := _out_buffer
	_out_buffer = RID()
	_out_buffer_bytes = 0
	var ubo := _params_ubo
	_params_ubo = RID()
	var owned := _owns_shared_ref
	_owns_shared_ref = false
	if _rd != null and (buf.is_valid() or ubo.is_valid() or owned):
		RenderingServer.call_on_render_thread(_free_rd_resources.bind(_rd, buf, ubo, owned))


static func _free_rd_resources(rd: RenderingDevice, buf: RID, ubo: RID, release_shared: bool) -> void:
	if rd == null:
		return
	if buf.is_valid():
		rd.free_rid(buf)
	if ubo.is_valid():
		rd.free_rid(ubo)
	if release_shared:
		_shared_ref_count = maxi(_shared_ref_count - 1, 0)
		if _shared_ref_count == 0:
			if _shared_ray_pipeline.is_valid():
				rd.free_rid(_shared_ray_pipeline)
				_shared_ray_pipeline = RID()
			if _shared_ray_shader.is_valid():
				rd.free_rid(_shared_ray_shader)
				_shared_ray_shader = RID()
			if _shared_blanket_pipeline.is_valid():
				rd.free_rid(_shared_blanket_pipeline)
				_shared_blanket_pipeline = RID()
			if _shared_blanket_shader.is_valid():
				rd.free_rid(_shared_blanket_shader)
				_shared_blanket_shader = RID()
			if _shared_sampler.is_valid():
				rd.free_rid(_shared_sampler)
				_shared_sampler = RID()


static func _compute_buffer_layout(active_grid: Vector2i, want_blanket: bool, want_edges: bool, per_face: bool) -> Dictionary:
	var n := active_grid.x * active_grid.y
	var hits_words := (n + 3) >> 2
	# Contiguous atomic counters and hit words need only one clear.
	var off_hits := _HEADER_WORDS
	var off_pts := off_hits + hits_words
	var off_nrm := off_pts + 3 * n
	var off_col := off_nrm + 3 * n
	var off_dist := off_col + 4 * n
	var off_faces := off_dist + n
	# PER_VERTEX emits one fan per 2x2 cell. PER_FACE emits a fan per hit,
	# but only the outside four edges are included in its wireframe.
	var cells := n if per_face else (active_grid.x - 1) * (active_grid.y - 1)
	var max_tris := (4 * cells) if want_blanket else 0
	var off_edges := off_faces + 9 * max_tris
	var edge_verts_per_cell := 8 if per_face else 16
	var max_edge_verts := edge_verts_per_cell * cells if want_blanket and want_edges else 0
	var total_words := off_edges + 3 * max_edge_verts
	return {
		"n": n,
		"hits_words": hits_words,
		"off_pts": off_pts,
		"off_nrm": off_nrm,
		"off_col": off_col,
		"off_dist": off_dist,
		"off_hits": off_hits,
		"off_faces": off_faces,
		"max_tris": max_tris,
		"off_edges": off_edges,
		"max_edge_verts": max_edge_verts,
		"total_bytes": total_words * 4,
		"want_blanket": want_blanket,
		"want_edges": want_blanket and want_edges,
	}


func _compile_shader(source: String, label: String) -> RID:
	var src := RDShaderSource.new()
	src.source_compute = source
	var spirv := _rd.shader_compile_spirv_from_source(src)
	if not spirv.compile_error_compute.is_empty():
		push_error("ProximitySensor %s shader failed: %s" % [label, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


func _ensure_resources_on_render_thread(required_bytes: int) -> bool:
	if not _owns_shared_ref:
		_shared_ref_count += 1
		_owns_shared_ref = true
	if not _shared_ray_shader.is_valid():
		_shared_ray_shader = _compile_shader(_RAY_COMPUTE_SRC, "ray")
		if not _shared_ray_shader.is_valid():
			return false
	if not _shared_ray_pipeline.is_valid():
		_shared_ray_pipeline = _rd.compute_pipeline_create(_shared_ray_shader)
	if not _shared_sampler.is_valid():
		var sampler_state := RDSamplerState.new()
		sampler_state.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
		sampler_state.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
		_shared_sampler = _rd.sampler_create(sampler_state)

	if not _params_ubo.is_valid():
		_params_ubo = _rd.uniform_buffer_create(_UBO_SIZE, _ubo_bytes)
		_u_params.clear_ids()
		_u_params.add_id(_params_ubo)

	if not _out_buffer.is_valid() or _out_buffer_bytes != required_bytes:
		if _out_buffer.is_valid():
			_rd.free_rid(_out_buffer)
		# Each dispatch clears counters and overwrites all active entries.
		_out_buffer = _rd.storage_buffer_create(required_bytes)
		_u_out.clear_ids()
		_u_out.add_id(_out_buffer)
		_out_buffer_bytes = required_bytes

	return (
		_shared_ray_pipeline.is_valid()
		and _shared_sampler.is_valid()
		and _params_ubo.is_valid()
		and _out_buffer.is_valid()
	)


func _render_callback(_effect_callback_type: int, render_data: RenderData) -> void:
	if _disposed or _rd == null or _submission.is_empty():
		return

	var stamp := _submission
	_submission = {}
	var rsb := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var rsd := render_data.get_render_scene_data()
	if rsb == null or rsd == null:
		_fail_capture(stamp)
		return

	var sz := rsb.get_internal_size()
	var active_grid: Vector2i = stamp.grid
	if sz != active_grid * 3:
		_fail_capture(stamp)
		return
	var per_face: bool = stamp.per_face
	var want_blanket: bool = stamp.blanket
	var want_edges: bool = stamp.wire
	# Plain sensors never compile the second pipeline. On failure, keep the
	# ray pass usable and let the sensor build faces on the CPU.
	if want_blanket and not _shared_blanket_pipeline.is_valid():
		if not _shared_blanket_shader.is_valid():
			_shared_blanket_shader = _compile_shader(_BLANKET_COMPUTE_SRC, "blanket")
		if _shared_blanket_shader.is_valid():
			_shared_blanket_pipeline = _rd.compute_pipeline_create(_shared_blanket_shader)
		want_blanket = _shared_blanket_pipeline.is_valid()
	var layout := _compute_buffer_layout(active_grid, want_blanket, want_edges, per_face)
	layout["stamp"] = stamp
	if not _ensure_resources_on_render_thread(layout.total_bytes):
		_fail_capture(stamp)
		return

	var depth_tex := rsb.get_depth_layer(0)
	var color_tex := rsb.get_color_layer(0)
	if not depth_tex.is_valid() or not color_tex.is_valid():
		_fail_capture(stamp)
		return

	var force_depth_normal: bool = stamp.depth_normal
	var has_nr := (not force_depth_normal) and rsb.has_texture(&"forward_clustered", &"normal_roughness")
	var nr_tex := rsb.get_texture(&"forward_clustered", &"normal_roughness") if has_nr else color_tex

	# Encode ParamsUBO (208 bytes, std140)
	var inv_proj := rsd.get_cam_projection().inverse()
	var cam_xf := rsd.get_cam_transform()
	var persp: bool = stamp.perspective

	var off := 0
	for col_i in 4:
		var c: Vector4 = inv_proj[col_i]
		_ubo_bytes.encode_float(off, c.x); off += 4
		_ubo_bytes.encode_float(off, c.y); off += 4
		_ubo_bytes.encode_float(off, c.z); off += 4
		_ubo_bytes.encode_float(off, c.w); off += 4

	var bx := cam_xf.basis.x
	var by := cam_xf.basis.y
	var bz := cam_xf.basis.z
	var bo := cam_xf.origin
	_ubo_bytes.encode_float(64, bx.x); _ubo_bytes.encode_float(68, bx.y); _ubo_bytes.encode_float(72, bx.z); _ubo_bytes.encode_float(76, 0.0)
	_ubo_bytes.encode_float(80, by.x); _ubo_bytes.encode_float(84, by.y); _ubo_bytes.encode_float(88, by.z); _ubo_bytes.encode_float(92, 0.0)
	_ubo_bytes.encode_float(96, bz.x); _ubo_bytes.encode_float(100, bz.y); _ubo_bytes.encode_float(104, bz.z); _ubo_bytes.encode_float(108, 0.0)
	_ubo_bytes.encode_float(112, bo.x); _ubo_bytes.encode_float(116, bo.y); _ubo_bytes.encode_float(120, bo.z); _ubo_bytes.encode_float(124, 1.0)

	_ubo_bytes.encode_s32(128, sz.x)
	_ubo_bytes.encode_s32(132, sz.y)
	_ubo_bytes.encode_s32(136, active_grid.x)
	_ubo_bytes.encode_s32(140, active_grid.y)

	var flags: int = (
		(1 if has_nr else 0)
		| (2 if force_depth_normal else 0)
		| (4 if persp else 0)
		| (8 if per_face else 0)
		| (16 if (want_blanket and want_edges) else 0)
	)
	_ubo_bytes.encode_s32(144, flags)
	_ubo_bytes.encode_s32(148, layout["max_tris"])
	_ubo_bytes.encode_s32(152, layout["max_edge_verts"])
	_ubo_bytes.encode_s32(156, 0)

	_ubo_bytes.encode_s32(160, layout["off_pts"])
	_ubo_bytes.encode_s32(164, layout["off_nrm"])
	_ubo_bytes.encode_s32(168, layout["off_col"])
	_ubo_bytes.encode_s32(172, layout["off_dist"])

	_ubo_bytes.encode_s32(176, layout["off_hits"])
	_ubo_bytes.encode_s32(180, layout["off_faces"])
	_ubo_bytes.encode_s32(184, layout["off_edges"])
	_ubo_bytes.encode_s32(188, 0)

	var dom_grid := float(maxi(active_grid.x, active_grid.y))
	var base_cell := float(stamp.span) / dom_grid
	var persp_factor := (2.0 * tan(deg_to_rad(stamp.angle * 0.5))) / dom_grid if persp else 0.0
	var max_edge_sq := float(stamp.edge_length) * float(stamp.edge_length)
	_ubo_bytes.encode_float(192, stamp.near_z)
	_ubo_bytes.encode_float(196, max_edge_sq)
	_ubo_bytes.encode_float(200, base_cell)
	_ubo_bytes.encode_float(204, persp_factor)

	_rd.buffer_update(_params_ubo, 0, _UBO_SIZE, _ubo_bytes)
	# Clear atomic counters header (16 bytes) and hit bytes region before Pass 1.
	_rd.buffer_clear(_out_buffer, 0, int(layout["off_pts"]) * 4)

	_u_depth.clear_ids(); _u_depth.add_id(_shared_sampler); _u_depth.add_id(depth_tex)
	_u_color.clear_ids(); _u_color.add_id(_shared_sampler); _u_color.add_id(color_tex)
	_u_nr.clear_ids(); _u_nr.add_id(_shared_sampler); _u_nr.add_id(nr_tex)

	var ray_set := UniformSetCacheRD.get_cache(_shared_ray_shader, 0, _ray_uniforms)
	if not ray_set.is_valid():
		_fail_capture(stamp)
		return

	var groups_x := (active_grid.x + 7) >> 3
	var groups_y := (active_grid.y + 7) >> 3

	var cl := _rd.compute_list_begin()
	# Pass 1: Extract world points, world normals, sRGB colors, distances, hits
	_rd.compute_list_bind_compute_pipeline(cl, _shared_ray_pipeline)
	_rd.compute_list_bind_uniform_set(cl, ray_set, 0)
	_rd.compute_list_dispatch(cl, groups_x, groups_y, 1)

	# Pass 2: Build Collision Blanket triangles (and optional wireframe edges) directly on GPU
	if layout.max_tris > 0:
		var blanket_set := UniformSetCacheRD.get_cache(_shared_blanket_shader, 0, _blanket_uniforms)
		if blanket_set.is_valid():
			_rd.compute_list_add_barrier(cl)
			_rd.compute_list_bind_compute_pipeline(cl, _shared_blanket_pipeline)
			_rd.compute_list_bind_uniform_set(cl, blanket_set, 0)
			_rd.compute_list_dispatch(cl, groups_x, groups_y, 1)
		else:
			layout["want_blanket"] = false

	_rd.compute_list_end()

	# Each asynchronous copy captures this dispatch before the next buffer clear.
	# Keeping only one copy in flight used to discard intermediate GPU results.
	if stamp.async_copy:
		var err := _rd.buffer_get_data_async(_out_buffer, _on_async_readback.bind(active_grid, layout))
		if err == OK:
			return
		push_warning("ProximitySensor async copy failed (%s), reading synchronously." % error_string(err))
	_on_async_readback(_rd.buffer_get_data(_out_buffer), active_grid, layout)


func _fail_capture(stamp: Dictionary) -> void:
	if not _disposed and result_callback.is_valid():
		result_callback.call_deferred(PackedByteArray(), stamp.grid, {"stamp": stamp})


func _on_async_readback(bytes: PackedByteArray, active_grid: Vector2i, layout: Dictionary) -> void:
	if _disposed:
		return
	if result_callback.is_valid():
		result_callback.call_deferred(bytes, active_grid, layout)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and not _disposed:
		_disposed = true
		var buf := _out_buffer
		_out_buffer = RID()
		_out_buffer_bytes = 0
		var ubo := _params_ubo
		_params_ubo = RID()
		var owned := _owns_shared_ref
		_owns_shared_ref = false
		if _rd != null and (buf.is_valid() or ubo.is_valid() or owned):
			RenderingServer.call_on_render_thread(_free_rd_resources.bind(_rd, buf, ubo, owned))
