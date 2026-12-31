@tool
extends RefCounted

## The "Save as preset" name prompt, shared by the inspector and the scene-tree context menu. It names the problem with a name as you type (empty, a path, a built-in's name),
## warns before replacing a project preset, and shows where the file goes.

## Ask for a preset name, then call [param save] with it (it returns an [enum Error]). On success
## the file system is rescanned.
static func popup(kind: String, title: String, default_name: String, save: Callable) -> void:
	var dialog := ConfirmationDialog.new()
	dialog.title = title
	dialog.ok_button_text = "Save"
	var box := VBoxContainer.new()
	box.custom_minimum_size = Vector2(340, 0)
	var name_edit := LineEdit.new()
	name_edit.placeholder_text = "Preset name, e.g. badlands"
	name_edit.text = default_name
	box.add_child(name_edit)
	var status := Label.new()
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(status)
	dialog.add_child(box)
	dialog.register_text_enter(name_edit)
	var refresh := func(text: String):
		status.text = status_text(kind, text)
		dialog.get_ok_button().disabled = not TerrainyPresets.name_problem(kind, text).is_empty()
	name_edit.text_changed.connect(refresh)
	refresh.call(default_name)
	dialog.confirmed.connect(func():
		var preset_name := name_edit.text.strip_edges()
		var err: Error = save.call(preset_name)
		if err == OK:
			print("[terrainy] Saved preset '%s' to %s" % [preset_name, TerrainyPresets.project_path(kind, preset_name)])
			EditorInterface.get_resource_filesystem().scan()
		else:
			push_error("[terrainy] Could not save preset '%s' (%s)" % [preset_name, error_string(err)]))
	dialog.visibility_changed.connect(func():
		if not dialog.visible:
			dialog.queue_free())
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()
	name_edit.grab_focus()
	name_edit.select_all()

## The line under the name field: the problem, a replace warning, or the target path.
static func status_text(kind: String, text: String) -> String:
	var problem := TerrainyPresets.name_problem(kind, text)
	if not problem.is_empty():
		return problem
	if TerrainyPresets.project_preset_exists(kind, text):
		return "A project preset named '%s' exists and will be replaced." % text.strip_edges()
	return "Saved to %s" % TerrainyPresets.project_path(kind, text)
