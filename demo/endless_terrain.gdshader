shader_type spatial;
render_mode cull_back;

uniform float noise_scale = 0.14;
uniform float height_scale = 4.2;
uniform float normal_eps = 0.18;

uniform vec3 color_water : source_color = vec3(0.10, 0.42, 0.78);
uniform vec3 color_sand  : source_color = vec3(0.84, 0.76, 0.52);
uniform vec3 color_grass : source_color = vec3(0.20, 0.62, 0.24);
uniform vec3 color_rock  : source_color = vec3(0.46, 0.38, 0.32);
uniform vec3 color_snow  : source_color = vec3(0.94, 0.96, 0.98);

varying float v_height_norm;
varying vec2 v_world_xz;

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float value_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);

	float a = hash21(i);
	float b = hash21(i + vec2(1.0, 0.0));
	float c = hash21(i + vec2(0.0, 1.0));
	float d = hash21(i + vec2(1.0, 1.0));

	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float terrain_fbm(vec2 p) {
	float val = 0.0;
	float amp = 0.54;
	float freq = 1.0;
	mat2 rot = mat2(vec2(0.8, 0.6), vec2(-0.6, 0.8));
	for (int i = 0; i < 4; i++) {
		val += amp * value_noise(p * freq);
		p = rot * p;
		freq *= 2.02;
		amp *= 0.48;
	}
	return val;
}

float sample_height(vec2 world_xz) {
	// Stationary world-space procedural hills + valleys (never scrolls or swims).
	float h = terrain_fbm(world_xz * noise_scale + vec2(3.7, -2.1));
	// Gentle broad rolling waves layered underneath for fun driving hills.
	h += 0.08 * sin(world_xz.x * 0.25) * cos(world_xz.y * 0.25);
	return max(h, 0.28);
}

void vertex() {
	vec2 world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
	float h = sample_height(world_xz);
	float hx = sample_height(world_xz + vec2(normal_eps, 0.0));
	float hz = sample_height(world_xz + vec2(0.0, normal_eps));

	VERTEX.y += (h - 0.5) * height_scale;
	v_height_norm = h;
	v_world_xz = world_xz;

	vec3 tangent_x = vec3(normal_eps, (hx - h) * height_scale, 0.0);
	vec3 tangent_z = vec3(0.0, (hz - h) * height_scale, normal_eps);
	NORMAL = normalize(cross(tangent_z, tangent_x));
}

void fragment() {
	float h = v_height_norm;
	vec3 col = color_water;
	col = mix(col, color_sand,  smoothstep(0.29, 0.34, h));
	col = mix(col, color_grass, smoothstep(0.35, 0.46, h));
	col = mix(col, color_rock,  smoothstep(0.62, 0.72, h));
	col = mix(col, color_snow,  smoothstep(0.75, 0.84, h));

	// Subtle world-space meter grid lines so speed & motion feel crisp.
	vec2 grid = abs(fract(v_world_xz - 0.5) - 0.5) / fwidth(v_world_xz);
	float line = 1.0 - min(min(grid.x, grid.y), 1.0);
	col = mix(col, col * 0.82, line * 0.35);

	ALBEDO = col;
	ROUGHNESS = h < 0.30 ? 0.15 : 0.85;
}
