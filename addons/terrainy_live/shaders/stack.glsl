#[compute]
#version 450
#include "fast_noise_lite.glslinc"

// The terrain, bottom to top. Every node of the scene tree is one op; every op runs over the
// rectangle its parents can reach. Nothing is cached: the whole list runs again on every change.
// Written by core/stack_encoder.gd (the struct layouts and stage numbers have to match).

layout(local_size_x = 8, local_size_y = 8) in;

const int CHUNK = 64;

struct Where {
	int kind;             // 0 everywhere, 1 area, 2 path
	int shape;            // area: 0 ellipse, 1 rectangle
	int parent;           // the Where this one is inside of, or -1
	float softness;       // share of the way from the edge to the middle
	float xx; float xz; float x0; float half_x;
	float zx; float zz; float z0; float half_z;
	int points; int point_count; int pad0; int pad1;
};
struct Op {
	int where; int kind; int i0; int i1;
	float f0; float f1; float f2; float f3;
	float f4; float f5; float f6; float f7;
	float f8; float f9; float f10; float f11;
};
struct Noise {
	int type; int fractal; int octaves; int seed;
	float frequency; float warp; float stretch; int cellular;
	float middle;         // the pattern's own average, taken off so that relief goes up as much as down
};

layout(set = 0, binding = 0, std430) buffer Heights { float h[]; };
layout(set = 0, binding = 1, std430) buffer Splats { uint splat[]; };                // splat_layers per sample, four materials each
layout(set = 0, binding = 2, std430) buffer Chunks { vec4 chunks[]; };       // min, max, hash bits
layout(set = 0, binding = 3, std430) readonly buffer Wheres { Where wheres[]; };
layout(set = 0, binding = 4, std430) readonly buffer Ops { Op ops[]; };
layout(set = 0, binding = 5, std430) readonly buffer Noises { Noise noises[]; };
layout(set = 0, binding = 6, std430) readonly buffer Luts { float lut[]; };
layout(set = 0, binding = 7, std430) buffer Points { vec4 pts[]; };          // x, own height, z, evened ground
layout(set = 0, binding = 8, std430) buffer Ground { float ground[]; };      // raw ground under each point
layout(set = 0, binding = 9, r32f) uniform writeonly image2D out_height;
layout(set = 0, binding = 10, rg16f) uniform writeonly image2D out_normal;
layout(set = 0, binding = 11, rgba8) uniform writeonly image2DArray out_splat;

layout(push_constant, std430) uniform Step {
	int stage; int op; int x0; int y0;
	int w; int d; int n; int src;
	int dst; int r; float cell; float origin;
	int first; int count; int splat_layers; int pad;
} pc;

const int STAGE_CLEAR = 0;
const int STAGE_HEIGHT = 1;
const int STAGE_BLUR_X = 2;
const int STAGE_BLUR_Z = 3;
const int STAGE_GROUND = 4;
const int STAGE_EVEN = 5;
const int STAGE_SURFACE = 6;
const int STAGE_OUTPUT = 7;
const int STAGE_CHUNKS = 8;
const int STAGE_FALL = 9;
const int STAGE_UNCOVER = 10;

const int OP_RAISE = 0;
const int OP_LEVEL = 1;
const int OP_ROUGHEN = 2;
const int OP_SMOOTH = 3;
const int OP_SURFACE = 4;

const int LUT_SIZE = 256;
const int BLOCK = 16;

int at(int layer, ivec2 p) { return (layer * pc.n + p.y) * pc.n + p.x; }
int splat_at(ivec2 p) { return (p.y * pc.n + p.x) * pc.splat_layers; }
float height(ivec2 p) { return h[at(0, clamp(p, ivec2(0), ivec2(pc.n - 1)))]; }

float curve(int from, float x) {
	float f = clamp(x, 0.0, 1.0) * float(LUT_SIZE - 1);
	int i = min(int(f), LUT_SIZE - 2);
	return mix(lut[from + i], lut[from + i + 1], f - float(i));
}

// Nearest place on a route within `reach`: distance, the route's own height, the evened ground.
// A route is stored as one bounding box per BLOCK segments, then its points.
vec3 nearest_on_route(Where a, vec2 p) {
	float best = a.half_x * a.half_x;
	vec3 found = vec3(1e20, 0.0, 0.0);
	int blocks = (a.point_count - 2) / BLOCK + 1;
	int first = a.points + blocks;
	for (int b = 0; b < blocks; b++) {
		vec4 box = pts[a.points + b];
		vec2 outside = max(max(box.xy - p, p - box.zw), vec2(0.0));
		if (dot(outside, outside) > best) continue;
		int end = min((b + 1) * BLOCK, a.point_count - 1);
		for (int i = b * BLOCK; i < end; i++) {
			vec4 from = pts[first + i];
			vec4 to = pts[first + i + 1];
			vec2 along = to.xz - from.xz;
			float len2 = dot(along, along);
			float t = len2 > 1e-12 ? clamp(dot(p - from.xz, along) / len2, 0.0, 1.0) : 0.0;
			vec2 off = from.xz + along * t - p;
			float d2 = dot(off, off);
			if (d2 < best) {
				best = d2;
				found = vec3(d2, mix(from.y, to.y, t), mix(from.w, to.w, t));
			}
		}
	}
	return vec3(sqrt(found.x), found.yz);
}

struct Here {
	float weight;   // how much an effect counts here: every parent's edge multiplied
	float middle;   // 0 at the edge of the innermost parent, 1 in its middle
	vec2 local;     // position in the innermost parent, for noise that moves with it
	float route;    // path parent: height of the route here
	float evened;   // path parent: evened-out ground along the route here
};

Here find_here(int id, vec2 p) {
	Here o = Here(1.0, 1.0, p, 0.0, 0.0);
	bool innermost = true;
	for (int guard = 0; guard < 32 && id >= 0; guard++) {
		Where a = wheres[id];
		float middle = 1.0;
		vec2 l = p;
		if (a.kind == 1) {
			l = vec2(a.xx * p.x + a.xz * p.y + a.x0, a.zx * p.x + a.zz * p.y + a.z0);
			vec2 q = abs(l) / vec2(a.half_x, a.half_z);
			middle = 1.0 - (a.shape == 1 ? max(q.x, q.y) : length(q));
		} else if (a.kind == 2) {
			vec3 r = nearest_on_route(a, p);
			middle = 1.0 - r.x / a.half_x;
			if (innermost) { o.route = r.y; o.evened = r.z; }
		}
		if (middle <= 0.0) { o.weight = 0.0; return o; }
		o.weight *= a.softness > 0.0 ? smoothstep(0.0, a.softness, middle) : 1.0;
		if (innermost) { o.middle = middle; o.local = l; innermost = false; }
		id = a.parent;
	}
	return o;
}

float noise_at(int id, vec2 p) {
	Noise s = noises[id];
	fnl_state st = fnlCreateState(s.seed);
	st.frequency = s.frequency;
	st.noise_type = s.type;
	st.fractal_type = s.fractal;
	st.octaves = s.octaves;
	st.cellular_distance_func = FNL_CELLULAR_DISTANCE_EUCLIDEAN;
	st.cellular_return_type = s.cellular;
	p.x /= s.stretch;
	if (s.warp > 0.0) {
		fnl_state bend = fnlCreateState(s.seed + 7919);
		bend.frequency = s.frequency;
		bend.domain_warp_amp = s.warp / s.frequency;
		fnlDomainWarp2D(bend, p.x, p.y);
	}
	return fnlGetNoise2D(st, p.x, p.y) - s.middle;
}

// 1 inside [from, to], fading to 0 over `soft` outside of it.
float within(float v, float from, float to, float soft) {
	if (soft <= 0.0) return v >= from && v <= to ? 1.0 : 0.0;
	return smoothstep(from - soft, from, v) * (1.0 - smoothstep(to, to + soft, v));
}

vec3 normal_at(ivec2 p) {
	return normalize(vec3(height(p - ivec2(1, 0)) - height(p + ivec2(1, 0)), 2.0 * pc.cell,
		height(p - ivec2(0, 1)) - height(p + ivec2(0, 1))));
}

void change_height(ivec2 g, vec2 p) {
	Op o = ops[pc.op];
	Here here = find_here(o.where, p);
	if (here.weight <= 0.0) return;
	int i = at(0, g);
	if (o.kind == OP_RAISE) {
		h[i] += here.weight * curve(o.i0, here.middle) * o.f0;
	} else if (o.kind == OP_ROUGHEN) {
		h[i] += here.weight * mix(1.0, here.middle, o.f1) * noise_at(o.i0, here.local) * o.f0;
	} else if (o.kind == OP_SMOOTH) {
		h[i] = mix(h[i], h[at(2, g)], here.weight * o.f0);
	} else if (o.kind == OP_LEVEL) {
		// i1: 0 a fixed height, 1 the route's own height, 2 the evened ground along the route,
		// 3 the ground at the middle of the area.
		float target = o.f0;
		if (o.i1 == 1) target += here.route;
		else if (o.i1 == 2) target += here.evened;
		else if (o.i1 == 3) target += ground[wheres[o.where].points];
		if (o.i0 == 1) target = min(target, h[i]);
		else if (o.i0 == 2) target = max(target, h[i]);
		h[i] = mix(h[i], target, here.weight * o.f1);
	}
}

// Surfaces come topmost first. Each takes its share of what is still uncovered, so it only ever
// touches its own material, however many there are. That rest is kept where the blur had its scratch.
void paint_surface(ivec2 g, vec2 p) {
	int rest = at(1, g);
	if (h[rest] < 0.002) return;
	Op o = ops[pc.op];
	float a = find_here(o.where, p).weight * o.f0;
	if (a <= 0.0) return;
	float y = height(g);
	if (o.f7 > 0.0) y += noise_at(o.i1, p) * o.f7;
	a *= within(degrees(acos(clamp(normal_at(g).y, 0.0, 1.0))), o.f1, o.f2, o.f3) * within(y, o.f4, o.f5, o.f6);
	if (a <= 0.0) return;
	int s = splat_at(g) + o.i0 / 4;
	vec4 v = unpackUnorm4x8(splat[s]);
	v[o.i0 % 4] += a * h[rest];
	splat[s] = packUnorm4x8(v);
	h[rest] *= 1.0 - a;
}

void main() {
	ivec2 q = ivec2(gl_GlobalInvocationID.xy);
	if (pc.stage == STAGE_GROUND || pc.stage == STAGE_FALL || pc.stage == STAGE_EVEN) {
		int i = int(gl_WorkGroupID.x * 64u + gl_LocalInvocationIndex);
		if (i >= pc.count) return;
		if (pc.stage == STAGE_GROUND) {
			vec2 at_grid = clamp((pts[pc.first + i].xz - pc.origin) / pc.cell, vec2(0.0), vec2(float(pc.n - 1)));
			ivec2 c = min(ivec2(at_grid), ivec2(pc.n - 2));
			vec2 f = at_grid - vec2(c);
			ground[pc.first + i] = mix(mix(height(c), height(c + ivec2(1, 0)), f.x),
				mix(height(c + ivec2(0, 1)), height(c + ivec2(1, 1)), f.x), f.y);
			return;
		}
		if (pc.stage == STAGE_FALL) {
			// Water: no point is higher than any before it, seen from the higher end. In place is safe:
			// a point that is already done holds the lowest so far, which changes nothing for the rest.
			bool forward = ground[pc.first] >= ground[pc.first + pc.count - 1];
			float low = ground[pc.first + i];
			for (int k = forward ? 0 : i + 1; k < (forward ? i : pc.count); k++) low = min(low, ground[pc.first + k]);
			ground[pc.first + i] = low;
			return;
		}
		// A window that shrinks towards both ends, so a route still starts and ends on the ground.
		int r = min(pc.r, min(i, pc.count - 1 - i));
		float sum = 0.0;
		for (int k = -r; k <= r; k++) sum += ground[pc.first + i + k];
		pts[pc.first + i].w = sum / float(2 * r + 1);
		return;
	}
	if (q.x >= pc.w || q.y >= pc.d) return;
	if (pc.stage == STAGE_CHUNKS) {
		vec2 range = vec2(1e20, -1e20);
		uint hash = 2166136261u;
		for (int y = 0; y <= CHUNK; y++) for (int x = 0; x <= CHUNK; x++) {
			float v = h[at(0, q * CHUNK + ivec2(x, y))];
			range = vec2(min(range.x, v), max(range.y, v));
			hash = (hash ^ floatBitsToUint(v)) * 16777619u;
		}
		// 16 bits each, so the hash survives the trip as two floats.
		chunks[q.y * pc.w + q.x] = vec4(range, float(hash & 0xffffu), float(hash >> 16));
		return;
	}
	ivec2 g = q + ivec2(pc.x0, pc.y0);
	vec2 p = vec2(pc.origin) + vec2(g) * pc.cell;
	if (pc.stage == STAGE_CLEAR) {
		h[at(0, g)] = 0.0;
		for (int k = 0; k < pc.splat_layers; k++) splat[splat_at(g) + k] = 0u;
	} else if (pc.stage == STAGE_HEIGHT) {
		change_height(g, p);
	} else if (pc.stage == STAGE_BLUR_X || pc.stage == STAGE_BLUR_Z) {
		ivec2 dir = pc.stage == STAGE_BLUR_X ? ivec2(1, 0) : ivec2(0, 1);
		float sigma = max(float(pc.r) * 0.5, 0.5);
		float sum = 0.0;
		float total = 0.0;
		for (int k = -pc.r; k <= pc.r; k++) {
			float w = exp(-0.5 * float(k * k) / (sigma * sigma));
			sum += w * h[at(pc.src, clamp(g + dir * k, ivec2(0), ivec2(pc.n - 1)))];
			total += w;
		}
		h[at(pc.dst, g)] = sum / total;
	} else if (pc.stage == STAGE_UNCOVER) {
		h[at(1, g)] = 1.0;
	} else if (pc.stage == STAGE_SURFACE) {
		paint_surface(g, p);
	} else if (pc.stage == STAGE_OUTPUT) {
		imageStore(out_height, g, vec4(h[at(0, g)]));
		imageStore(out_normal, g, vec4(normal_at(g).xz, 0.0, 0.0));
		for (int k = 0; k < pc.splat_layers; k++) imageStore(out_splat, ivec3(g, k), unpackUnorm4x8(splat[splat_at(g) + k]));
	}
}
