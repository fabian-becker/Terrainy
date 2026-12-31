shader_type spatial;
render_mode cull_back, depth_draw_never, specular_schlick_ggx;

// Demo-only lake plane. Sample the opaque ground so the shallow band follows edits.
uniform sampler2D depth_map : hint_depth_texture, repeat_disable, filter_nearest;
uniform vec3 deep : source_color = vec3(0.035, 0.33, 0.43);
uniform vec3 shallows : source_color = vec3(0.21, 0.76, 0.71);
varying vec2 world_xz;

void vertex() {
	world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

void fragment() {
	float depth = textureLod(depth_map, SCREEN_UV, 0.0).r;
	vec3 ndc = vec3(SCREEN_UV * 2.0 - 1.0, depth);
	#if CURRENT_RENDERER == RENDERER_COMPATIBILITY
		ndc.z = depth * 2.0 - 1.0;
	#endif
	vec4 floor_view = INV_PROJECTION_MATRIX * vec4(ndc, 1.0);
	float thickness = max(0.0, VERTEX.z - floor_view.z / floor_view.w);
	vec2 p = world_xz;
	float ripple = sin(p.y * 4.1 + sin(p.x * 0.8 + TIME) + TIME * 1.4);
	float cross_wave = sin(dot(p, vec2(1.3, 2.2)) - TIME * 1.1 + ripple);
	float wave = ripple * 0.6 + cross_wave * 0.4;
	float edge = 1.0 - smoothstep(0.02, 0.34 + 0.08 * wave, thickness);
	vec3 water = mix(shallows, deep, smoothstep(0.0, 8.0, thickness));
	float fresnel = pow(1.0 - max(dot(VIEW, NORMAL), 0.0), 3.0);
	ALBEDO = mix(water, vec3(0.47, 0.75, 0.85), 0.55 * fresnel + edge * 0.5);
	float wave_fade = 1.0 - smoothstep(70.0, 260.0, -VERTEX.z);
	NORMAL = normalize(NORMAL + wave_fade * mat3(VIEW_MATRIX) * vec3(0.035 * cross_wave, 0.0, 0.055 * wave));
	ROUGHNESS = 0.23;
	ALPHA = mix(0.45, 0.98, smoothstep(0.0, 2.8, thickness));
}
