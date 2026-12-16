shader_type spatial;
render_mode cull_back;

uniform vec2 scroll_speed = vec2(0.35, 0.2);
uniform float noise_scale = 0.75;
uniform float height_scale = 0.75;
uniform float normal_eps = 0.05;

uniform vec3 color_water : source_color = vec3(0.10, 0.42, 0.78);
uniform vec3 color_sand  : source_color = vec3(0.84, 0.76, 0.52);
uniform vec3 color_grass : source_color = vec3(0.20, 0.62, 0.24);
uniform vec3 color_rock  : source_color = vec3(0.46, 0.38, 0.32);
uniform vec3 color_snow  : source_color = vec3(0.94, 0.96, 0.98);

varying float v_height_norm;

#include "terrain_noise.gdshaderinc"

float sample_height(vec2 xz) {
	vec2 p = xz * noise_scale + TIME * scroll_speed;
	float h = terrain_fbm(p, 0.55, 2.05);
	// Flatten lowest valleys slightly so water pools look natural.
	return max(h, 0.34);
}

void vertex() {
	float step_size = max(abs(normal_eps), 0.0001);
	float h = sample_height(VERTEX.xz);
	float hx = sample_height(VERTEX.xz + vec2(step_size, 0.0));
	float hz = sample_height(VERTEX.xz + vec2(0.0, step_size));

	VERTEX.y += (h - 0.5) * height_scale;
	v_height_norm = h;

	// Divide the cross product by the common positive step before normalizing.
	NORMAL = normalize(vec3((h - hx) * height_scale, step_size, (h - hz) * height_scale));
}

void fragment() {
	float h = v_height_norm;
	vec3 col = color_water;
	col = mix(col, color_sand,  smoothstep(0.35, 0.40, h));
	col = mix(col, color_grass, smoothstep(0.41, 0.50, h));
	col = mix(col, color_rock,  smoothstep(0.64, 0.74, h));
	col = mix(col, color_snow,  smoothstep(0.77, 0.86, h));

	ALBEDO = col;
	ROUGHNESS = h < 0.36 ? 0.15 : 0.85;
}
