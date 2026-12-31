extends SceneTree

## Dependency-free headless test runner for Terrainy 2 (ported 0.x harness).
##
## Usage:
##     godot --headless --path . --script res://addons/terrainy/tests/run_tests.gd
##
## Options (pass after a bare `--`):
##     --verbose             print one line per test instead of only failures
##     --filter=<substring>  only run tests whose "<case>::<test>" label contains the
##                           substring (repeatable)
##
## Exits with code 0 when every test passes, 1 otherwise, so CI can rely on the exit code.

const SETTLE_FRAMES: int = 5

const TestRunner = preload("res://addons/terrainy/tests/framework/test_runner.gd")

## Loaded after the logger is installed (see the 0.x harness notes).
const CASES: PackedStringArray = [
	"res://addons/terrainy/tests/cases/test_eval_core.gd",
	"res://addons/terrainy/tests/cases/test_scale_invariance.gd",
	"res://addons/terrainy/tests/cases/test_mesh_seams.gd",
	"res://addons/terrainy/tests/cases/test_lod_streaming.gd",
	"res://addons/terrainy/tests/cases/test_freeze_guards.gd",
	"res://addons/terrainy/tests/cases/test_field_composition.gd",
	"res://addons/terrainy/tests/cases/test_band_parallelism.gd",
	"res://addons/terrainy/tests/cases/test_dirty_rect_compose.gd",
	"res://addons/terrainy/tests/cases/test_configuration_warnings.gd",
	"res://addons/terrainy/tests/cases/test_inspector_layout.gd",
	"res://addons/terrainy/tests/cases/test_presets.gd",
	"res://addons/terrainy/tests/cases/test_mesh_generator.gd",
	"res://addons/terrainy/tests/cases/test_corridor_domain.gd",
	"res://addons/terrainy/tests/cases/test_hierarchy_composition.gd",
	"res://addons/terrainy/tests/cases/test_regression_hierarchy.gd",
	"res://addons/terrainy/tests/cases/test_masks.gd",
	"res://addons/terrainy/tests/cases/test_regression_masks.gd",
	"res://addons/terrainy/tests/cases/test_modifiers.gd",
	"res://addons/terrainy/tests/cases/test_noise_modifier.gd",
	"res://addons/terrainy/tests/cases/test_route_tool.gd",
	"res://addons/terrainy/tests/cases/test_regression_modifiers.gd",
	"res://addons/terrainy/tests/cases/test_heightmap_node.gd",
	"res://addons/terrainy/tests/cases/test_regression_fields.gd",
	"res://addons/terrainy/tests/cases/test_paint_layers.gd",
	"res://addons/terrainy/tests/cases/test_texture_paint.gd",
	"res://addons/terrainy/tests/cases/test_regression_surface.gd",
	"res://addons/terrainy/tests/cases/test_chunks_collision.gd",
	"res://addons/terrainy/tests/cases/test_holes.gd",
	"res://addons/terrainy/tests/cases/test_collision_settle.gd",
	"res://addons/terrainy/tests/cases/test_navigation.gd",
	"res://addons/terrainy/tests/cases/test_scatter.gd",
	"res://addons/terrainy/tests/cases/test_regression_holes_scatter.gd",
	"res://addons/terrainy/tests/cases/test_material.gd",
	"res://addons/terrainy/tests/cases/test_api.gd",
	"res://addons/terrainy/tests/cases/test_bake.gd",
	"res://addons/terrainy/tests/cases/test_async_pipeline.gd",
	"res://addons/terrainy/tests/cases/test_editor_tools.gd",
	"res://addons/terrainy/tests/cases/test_demo.gd",
	"res://addons/terrainy/tests/cases/test_namespace.gd",
	"res://addons/terrainy/tests/cases/test_gpu_parity.gd",
	"res://addons/terrainy/tests/cases/test_regression_generator_render.gd",
	"res://addons/terrainy/tests/cases/test_regression_editor_api.gd",
	"res://addons/terrainy/tests/cases/test_regression_generator_core.gd",
	"res://addons/terrainy/tests/cases/test_regression_modes.gd",
	"res://addons/terrainy/tests/cases/test_regression_paint.gd",
	"res://addons/terrainy/tests/cases/test_regression_pipeline.gd",
	"res://addons/terrainy/tests/cases/test_interaction_fields_masks.gd",
	"res://addons/terrainy/tests/cases/test_interaction_groups.gd",
	"res://addons/terrainy/tests/cases/test_interaction_modifiers.gd",
	"res://addons/terrainy/tests/cases/test_interaction_paint.gd",
	"res://addons/terrainy/tests/cases/test_interaction_surface.gd",
	"res://addons/terrainy/tests/cases/test_interaction_scatter.gd",
	"res://addons/terrainy/tests/cases/test_interaction_holes.gd",
	"res://addons/terrainy/tests/cases/test_interaction_renderer.gd",
	"res://addons/terrainy/tests/cases/test_interaction_streaming.gd",
	"res://addons/terrainy/tests/cases/test_interaction_editor.gd",
	"res://addons/terrainy/tests/cases/test_interaction_async.gd",
	"res://addons/terrainy/tests/cases/test_regression_dispatch_order.gd",
	"res://addons/terrainy/tests/cases/test_regression_terrain_ready.gd",
]

## Every `*.gd` here must appear in [constant CASES] exactly once. A case file that no CASES line
## names still loads fine and prints nothing, so a dropped registration is invisible in a green
## run: an earlier sweep lost two interaction cases that way.
const CASES_DIR: String = "res://addons/terrainy/tests/cases/"

var _runner = null
var _ran: bool = false
var _settle_frames: int = 0

func _initialize() -> void:
	_runner = TestRunner.new()
	_runner.start_error_capture()
	_parse_user_args(_runner)

## Registry audit, run before the first case: duplicates, dangling entries, and files on disk that
## nothing registers. Reported through the runner so the summary and the exit code both carry it.
func _audit_registry(runner) -> void:
	var registered := {}
	var problems := 0
	for path in CASES:
		if registered.has(path):
			runner.fail_suite("CASES lists the same case twice: %s" % path)
			problems += 1
			continue
		registered[path] = true
		if not ResourceLoader.exists(path):
			runner.fail_suite("CASES entry does not resolve to a file: %s" % path)
			problems += 1
	var on_disk := 0
	var dir := DirAccess.open(CASES_DIR)
	if dir == null:
		runner.fail_suite("cases directory cannot be opened: %s" % CASES_DIR)
		problems += 1
	else:
		for file in dir.get_files():
			if not file.ends_with(".gd"):
				continue
			on_disk += 1
			var path: String = CASES_DIR + file
			if not registered.has(path):
				runner.fail_suite("case script on disk is not registered in CASES: %s" % path)
				problems += 1
	print("Registry audit: %d registered, %d on disk, %d problem(s)" % [CASES.size(), on_disk, problems])

func _process(_delta: float) -> bool:
	if not _ran:
		_ran = true
		var start := Time.get_ticks_msec()
		_audit_registry(_runner)
		for case_path in _get_case_paths():
			_runner.set_error_context("loading %s" % case_path)
			var case_script = load(case_path)
			if case_script is Script:
				_runner.run_case(case_script, self)
			else:
				_runner.fail_suite("Could not load test case: %s" % case_path)
		_runner.set_error_context("suite deferred processing / teardown")
		print("Suite finished in %d ms" % (Time.get_ticks_msec() - start))
		return false
	_settle_frames += 1
	if _settle_frames < SETTLE_FRAMES:
		return false
	_runner.set_error_context("suite final frame / tree shutdown")
	quit(1)
	return true

func _finalize() -> void:
	if _runner != null:
		quit(_runner.report())
		_runner.stop_error_capture()

func _get_case_paths() -> PackedStringArray:
	return CASES

func _parse_user_args(runner) -> void:
	for arg in OS.get_cmdline_user_args():
		if arg == "--verbose":
			runner.verbose = true
		elif arg.begins_with("--filter="):
			runner.filters.append(arg.trim_prefix("--filter="))
