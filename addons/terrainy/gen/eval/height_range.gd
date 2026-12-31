@tool
extends RefCounted

## ONE reading of an author's height range, shared by every clamp in the addon.
##
## `min_height > max_height` is a typo, not an instruction, and it reads differently depending on
## how a clamp consumes it:
##
## - `clampf(v, hi, lo)` is non-monotonic — for most inputs it returns a number OUTSIDE the range
##   the author typed, with both bounds ending up in the result.
## - `maxf(t, lo)` then `minf(t, hi)`, i.e. the order a row pass evaluates in, lands every sample on
##   the SMALLER of the two numbers. That is what a clamp modifier did to a 10/0 range: it flattened
##   its whole pass to 0 m, while the generator's own clamp read the same pair as [0, 10] and left a
##   5 m base at 5 m. Two opposite readings of one typo, and the modifier's was silent.
##
## So there is one normalisation and one sentence. The call sites are
##
## - `gen/eval/composer.gd` — the generator's own `[min_height, max_height]` clamp that ends a compose,
## - `gen/eval/modifier_snapshot.gd` — the clamp modifier's row pass,
## - `gen/terrain_generator.gd` — the per-stroke repaint clamp (a painted region must not wait for the
##   next full rebuild to respect the band),
## - `gen/build/rebuild_controller.gd` — the clamp the paint stage's map takes after a stroke.
##
## `use_min` / `use_max` follow the NORMALISED pair: `use_max` caps at the larger of the two numbers,
## `use_min` floors at the smaller one, whichever of the two fields the author typed it into.

## The pair as the interval the author meant: `(min(lo, hi), max(lo, hi))`.
static func normalised(min_height: float, max_height: float) -> Vector2:
	return Vector2(minf(min_height, max_height), maxf(min_height, max_height))

## True when the author typed the bounds the wrong way round (`min_height > max_height`).
static func is_inverted(min_height: float, max_height: float) -> bool:
	return min_height > max_height

## The one sentence a swapped pair is reported with, so the typo is visible in the Output panel
## instead of being silently reinterpreted. [param context] names the range it belongs to
## (`"clamp modifier"`, `"the generator's height range"`).
static func warning_text(context: String, min_height: float, max_height: float) -> String:
	var band := normalised(min_height, max_height)
	return "[Terrainy] %s: min_height %s is above max_height %s -- the bounds are swapped, so the range is read as [%s, %s] (the larger number is the ceiling)" % [
		context, str(min_height), str(max_height), str(band.x), str(band.y)]
