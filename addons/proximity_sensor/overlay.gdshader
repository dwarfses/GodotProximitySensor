shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, shadows_disabled, fog_disabled;

// Compatibility (OpenGL) tiled multi-ray fallback shader for ProximitySensor.
// Each ray (rx, ry) occupies a 3x3 pixel tile in a (grid_size * 3) viewport:
//   local (0, 0): High 12 bits of 24-bit error-tolerant normalized linear depth (3 x base-16)
//   local (1, 0): World-space surface normal encoded in [0, 1]
//   local (2, 0): Scene color at tile center pixel
//   local (0, 1): Hit flag in R channel (1.0 = hit, 0.0 = sky/miss)
//   local (1, 1): Low 12 bits of 24-bit error-tolerant normalized linear depth (3 x base-16)

uniform sampler2D depth_texture : hint_depth_texture, repeat_disable, filter_nearest;
uniform sampler2D screen_texture : hint_screen_texture, repeat_disable, filter_nearest;
uniform vec2 expected_vp_size = vec2(3.0, 3.0);
uniform float cam_near = 0.005;
uniform float cam_far = 1.005;

void vertex() {
	// Collapse quad outside clip space for every viewport other than this sensor's viewport.
	if (abs(VIEWPORT_SIZE.x - expected_vp_size.x) > 0.5 || abs(VIEWPORT_SIZE.y - expected_vp_size.y) > 0.5) {
		POSITION = vec4(2.0, 2.0, 2.0, 1.0);
	} else {
		POSITION = vec4(VERTEX.xy * 2.0, 0.0, 1.0);
	}
}

// 24-bit error-tolerant packing split across 2 RGB pixels (6 x base-16 nibbles).
// Each nibble d in 0..15 maps to (d * 16 + 8) / 255.0 -> 16 LSB spacing (+/-7.5 LSB immunity),
// giving 16,777,216 exact depth levels immune to OpenGL sRGB/dither rounding even near 0.
vec3 pack_24bit_hi(int scaled) {
	int n0 = (scaled >> 20) & 15;
	int n1 = (scaled >> 16) & 15;
	int n2 = (scaled >> 12) & 15;
	return vec3(float(n0 * 16 + 8), float(n1 * 16 + 8), float(n2 * 16 + 8)) / 255.0;
}

vec3 pack_24bit_lo(int scaled) {
	int n3 = (scaled >> 8) & 15;
	int n4 = (scaled >> 4) & 15;
	int n5 = scaled & 15;
	return vec3(float(n3 * 16 + 8), float(n4 * 16 + 8), float(n5 * 16 + 8)) / 255.0;
}

vec3 view_pos_at(vec2 uv, float raw_d, mat4 inv_proj) {
	// Godot Compatibility GLES3 uses [-1, 1] NDC for z, and INV_PROJECTION_MATRIX maps SCREEN_UV directly.
	vec4 clip = vec4(uv * 2.0 - 1.0, raw_d * 2.0 - 1.0, 1.0);
	vec4 view = inv_proj * clip;
	return view.xyz / view.w;
}

void fragment() {
	ivec2 px = ivec2(FRAGCOORD.xy);
	ivec2 tile = px / 3;
	ivec2 local_px = px - tile * 3;

	vec2 texel = 1.0 / VIEWPORT_SIZE;
	vec2 center_uv = (vec2(tile * 3 + ivec2(1, 1)) + 0.5) * texel;

	// Auto-detect Reversed-Z vs Standard-Z from INV_PROJECTION_MATRIX.
	vec4 v_neg = INV_PROJECTION_MATRIX * vec4(0.0, 0.0, -1.0, 1.0);
	vec4 v_pos = INV_PROJECTION_MATRIX * vec4(0.0, 0.0, 1.0, 1.0);
	bool reversed_z = (-v_neg.z / v_neg.w) > (-v_pos.z / v_pos.w);

	float raw_d = textureLod(depth_texture, center_uv, 0.0).r;
	bool hit = reversed_z ? (raw_d > 1e-6) : (raw_d < 1.0 - 1e-6);

	vec3 out_rgb = vec3(0.0);
	if (local_px.y == 0) {
		if (local_px.x == 0) {
			vec3 vp_c = view_pos_at(center_uv, raw_d, INV_PROJECTION_MATRIX);
			float linear_d = -vp_c.z;
			float norm_depth = hit ? clamp((linear_d - cam_near) / max(cam_far - cam_near, 1e-6), 0.0, 1.0) : 1.0;
			int scaled = int(round(norm_depth * 16777215.0));
			out_rgb = pack_24bit_hi(scaled);
		} else if (local_px.x == 1) {
			vec3 world_n = vec3(0.0, 1.0, 0.0);
			if (hit) {
				vec3 vp_c = view_pos_at(center_uv, raw_d, INV_PROJECTION_MATRIX);

				vec2 uv_r = center_uv + vec2(texel.x, 0.0);
				vec2 uv_l = center_uv - vec2(texel.x, 0.0);
				// Screen UV: y - texel.y is UP (+Y in view space), y + texel.y is DOWN (-Y in view space).
				vec2 uv_u = center_uv - vec2(0.0, texel.y);
				vec2 uv_d = center_uv + vec2(0.0, texel.y);

				float d_r = textureLod(depth_texture, uv_r, 0.0).r;
				float d_l = textureLod(depth_texture, uv_l, 0.0).r;
				float d_u = textureLod(depth_texture, uv_u, 0.0).r;
				float d_d = textureLod(depth_texture, uv_d, 0.0).r;

				bool hit_r = reversed_z ? (d_r > 1e-6) : (d_r < 1.0 - 1e-6);
				bool hit_l = reversed_z ? (d_l > 1e-6) : (d_l < 1.0 - 1e-6);
				bool hit_u = reversed_z ? (d_u > 1e-6) : (d_u < 1.0 - 1e-6);
				bool hit_d = reversed_z ? (d_d > 1e-6) : (d_d < 1.0 - 1e-6);

				vec3 dx;
				if (hit_r && (!hit_l || abs(d_r - raw_d) <= abs(d_l - raw_d))) {
					dx = view_pos_at(uv_r, d_r, INV_PROJECTION_MATRIX) - vp_c;
				} else if (hit_l) {
					dx = vp_c - view_pos_at(uv_l, d_l, INV_PROJECTION_MATRIX);
				} else {
					dx = vec3(1.0, 0.0, 0.0);
				}

				vec3 dy;
				if (hit_u && (!hit_d || abs(d_u - raw_d) <= abs(d_d - raw_d))) {
					dy = view_pos_at(uv_u, d_u, INV_PROJECTION_MATRIX) - vp_c;
				} else if (hit_d) {
					dy = vp_c - view_pos_at(uv_d, d_d, INV_PROJECTION_MATRIX);
				} else {
					dy = vec3(0.0, 1.0, 0.0);
				}

				vec3 c_n = cross(dx, dy);
				vec3 view_n = dot(c_n, c_n) > 1e-16 ? normalize(c_n) : vec3(0.0, 0.0, 1.0);
				if (view_n.z < 0.0) {
					view_n = -view_n;
				}
				world_n = normalize((INV_VIEW_MATRIX * vec4(view_n, 0.0)).xyz);
			}
			// Map [-1, 1] -> [1/255, 255/255] centered at exact 128/255 so 0.0 has zero quantization bias.
			out_rgb = (world_n * 127.0 + 128.0) / 255.0;
		} else {
			out_rgb = hit ? textureLod(screen_texture, center_uv, 0.0).rgb : vec3(0.0);
		}
	} else if (local_px.y == 1) {
		if (local_px.x == 0) {
			out_rgb = vec3(hit ? 1.0 : 0.0, 0.0, 0.0);
		} else if (local_px.x == 1) {
			vec3 vp_c = view_pos_at(center_uv, raw_d, INV_PROJECTION_MATRIX);
			float linear_d = -vp_c.z;
			float norm_depth = hit ? clamp((linear_d - cam_near) / max(cam_far - cam_near, 1e-6), 0.0, 1.0) : 1.0;
			int scaled = int(round(norm_depth * 16777215.0));
			out_rgb = pack_24bit_lo(scaled);
		}
	}

	ALBEDO = out_rgb;
}
