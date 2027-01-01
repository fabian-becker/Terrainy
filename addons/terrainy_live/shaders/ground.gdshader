shader_type spatial;
render_mode cull_back, depth_draw_opaque;

// Lifts the flat chunk mesh to the height map and covers it with the surfaces of the splat map.
// The normals come from a map per pixel, so a coarse chunk far away is lit like a fine one.

uniform sampler2D height_map : filter_nearest, repeat_disable;
uniform sampler2D normal_map : filter_linear, repeat_disable;
uniform sampler2DArray splat_map : filter_linear, repeat_disable;
uniform mat4 to_terrain;
uniform float size = 256.0;
uniform int samples = 257;
uniform float skirt = 16.0;
uniform int revision = 0;

uniform int surface_count = 0;
uniform vec4 surface_tint[256] : source_color;
uniform vec4 surface_look[256]; // 1 / tile size, normal strength, roughness
uniform sampler2DArray albedo_maps : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2DArray detail_maps : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2DArray roughness_maps : filter_linear_mipmap_anisotropic, repeat_enable;

varying vec3 ground;

void vertex() {
	ground = (to_terrain * MODEL_MATRIX * vec4(VERTEX.x, 0.0, VERTEX.z, 1.0)).xyz;
	ivec2 at = ivec2(round((ground.xz / size + 0.5) * float(samples - 1)));
	ground.y = texelFetch(height_map, clamp(at, ivec2(0), ivec2(samples - 1)), 0).r;
	// The skirt has to be as deep as a coarse chunk can be wrong, and the same everywhere: at the rim of
	// the terrain a shorter one would show the others behind it.
	VERTEX.y = ground.y + VERTEX.y * skirt;
}

struct Look { vec3 albedo; float roughness; vec3 bend; float top; };

Look look_at_ground(int i, vec3 n, float side, vec3 dx, vec3 dy) {
	float s = surface_look[i].x;
	vec3 p = ground * s;
	dx *= s;
	dy *= s;
	float layer = float(i);
	vec3 color = textureGrad(albedo_maps, vec3(p.xz, layer), dx.xz, dy.xz).rgb;
	float rough = textureGrad(roughness_maps, vec3(p.xz, layer), dx.xz, dy.xz).r;
	vec2 d = textureGrad(detail_maps, vec3(p.xz, layer), dx.xz, dy.xz).rg * 2.0 - 1.0;
	vec3 bend = vec3(d.x, 0.0, -d.y);
	if (side > 0.0) {
		// Seen from above, a texture smears down a cliff: take it from the sides there.
		vec2 w = pow(abs(n.xz) + 0.0001, vec2(4.0));
		w /= w.x + w.y;
		vec2 flip = vec2(1.0, -1.0);
		vec3 a = textureGrad(albedo_maps, vec3(p.zy * flip, layer), dx.zy * flip, dy.zy * flip).rgb;
		vec3 b = textureGrad(albedo_maps, vec3(p.xy * flip, layer), dx.xy * flip, dy.xy * flip).rgb;
		vec2 da = textureGrad(detail_maps, vec3(p.zy * flip, layer), dx.zy * flip, dy.zy * flip).rg * 2.0 - 1.0;
		vec2 db = textureGrad(detail_maps, vec3(p.xy * flip, layer), dx.xy * flip, dy.xy * flip).rg * 2.0 - 1.0;
		color = mix(color, a * w.x + b * w.y, side);
		bend = mix(bend, vec3(0.0, da.y, da.x) * w.x + vec3(db.x, db.y, 0.0) * w.y, side);
	}
	return Look(color * surface_tint[i].rgb, rough * surface_look[i].z, bend * surface_look[i].y, dot(color, vec3(0.333)));
}

// Where two surfaces meet, the bright grains of a texture show first. The weights are only known once
// per cell; this turns the blur between two of them into an edge that follows the texture.
float edge(float weight, float top) {
	return weight * weight * (0.15 + top * top * 2.0);
}

void fragment() {
	vec2 uv = ((ground.xz / size + 0.5) * float(samples - 1) + 0.5) / float(samples);
	vec2 flat_normal = texture(normal_map, uv).rg;
	vec3 n = vec3(flat_normal.x, sqrt(max(1.0 - dot(flat_normal, flat_normal), 0.0)), flat_normal.y);
	float steep = 1.0 - n.y;
	float side = smoothstep(0.22, 0.42, steep);
	vec3 dx = dFdx(ground);
	vec3 dy = dFdy(ground);
	vec3 color = vec3(0.0);
	vec3 bend = vec3(0.0);
	float rough = 0.0;
	float covered = 0.0;
	float rest = 1.0;
	vec4 weights = vec4(0.0);
	for (int i = 0; i < surface_count; i++) {
		if (i % 4 == 0) {
			weights = textureLod(splat_map, vec3(uv, float(i / 4)), 0.0);
			if (all(lessThan(weights, vec4(0.004)))) {
				i += 3;
				continue;
			}
		}
		float w = weights[i % 4];
		if (w < 0.004) continue;
		Look look = look_at_ground(i, n, side, dx, dy);
		rest -= w;
		w = edge(w, look.top);
		color += look.albedo * w;
		rough += look.roughness * w;
		bend += look.bend * w;
		covered += w;
	}
	// Ground without a surface is clay, darker where it is steep, so a bare shape is easy to read.
	float bare = edge(max(rest, 0.0), 0.5) + 0.00001;
	vec3 clay = mix(vec3(0.56, 0.58, 0.52), vec3(0.34, 0.32, 0.31), smoothstep(0.03, 0.55, steep));
	ALBEDO = (color + clay * bare) / (covered + bare);
	ROUGHNESS = (rough + 0.85 * bare) / (covered + bare);
	SPECULAR = 0.35;
	bend /= covered + bare;
	NORMAL = normalize((VIEW_MATRIX * vec4(MODEL_NORMAL_MATRIX * normalize(n + bend), 0.0)).xyz);
}
