extends SceneTree

## Tests for Terrainy Live. They compute real terrain, so they need a window and a GPU:
##     godot --path . --rendering-method forward_plus --script res://addons/terrainy_live/tests/run_tests.gd
## With --headless or the Compatibility renderer only test_saved.gd runs: a saved terrain has to work
## there too.
## After a bare `--`, words pick the tests whose file or name contains one of them, so the
## files can run side by side.
## Exits with 0 when everything passed.

const SAVED := "res://addons/terrainy_live/tests/test_saved.gd"
const CASES: PackedStringArray = [
	SAVED,
	"res://addons/terrainy_live/tests/test_stack.gd",
	"res://addons/terrainy_live/tests/test_terrain.gd",
	"res://addons/terrainy_live/tests/test_tools.gd",
]

## Godot reports script and engine errors to the log only. Any of them fails the run.
class Errors:
	extends Logger
	var lines := PackedStringArray()
	var _lock := Mutex.new()
	func _log_error(function: String, file: String, line: int, code: String, rationale: String, _notify: bool, type: int, _traces: Array) -> void:
		if type == ERROR_TYPE_WARNING:
			return
		_lock.lock()
		lines.append("%s:%d %s: %s" % [file, line, function, rationale if not rationale.is_empty() else code])
		_lock.unlock()

var failed := 0
var passed := 0
var _now := ""

func _initialize() -> void:
	_main.call_deferred()

func _main() -> void:
	var errors := Errors.new()
	OS.add_logger(errors)
	var words := OS.get_cmdline_user_args()
	var can_compute := RenderingServer.get_rendering_device() != null
	for path in CASES:
		if not can_compute and path != SAVED:
			print("skip  %s: this renderer cannot compute" % path.get_file())
			continue
		var script: GDScript = load(path)
		if script == null or not script.can_instantiate():
			_fail("cannot load " + path)
			continue
		for method in script.get_script_method_list():
			var test: String = method["name"]
			if not test.begins_with("test_") or not (words.is_empty() or Array(words).any(func(w): return (path + test).contains(w))):
				continue
			var case = script.new()
			case.t = self
			_now = test
			var before := failed
			var seen := errors.lines.size()
			var start := Time.get_ticks_msec()
			await case.call(test)
			for child in root.get_children():
				child.free()
			await process_frame
			for i in range(seen, errors.lines.size()):
				_fail("engine error: " + errors.lines[i])
			print("%s  %s (%d ms)" % ["ok  " if failed == before else "FAIL", test, Time.get_ticks_msec() - start])
	print("%d checks passed, %d failed" % [passed, failed])
	OS.remove_logger(errors)
	quit(1 if failed > 0 or passed == 0 else 0)

func check(what: String, ok: bool, detail: Variant = "") -> void:
	if ok:
		passed += 1
	else:
		_fail("%s %s" % [what, detail])

func near(what: String, got: float, want: float, tolerance := 0.01) -> void:
	check(what, absf(got - want) <= tolerance, "got %.4f, wanted %.4f" % [got, want])

func _fail(what: String) -> void:
	failed += 1
	print("     %s: %s" % [_now, what])
