@tool
extends EditorPlugin

# ProximitySensor registers itself globally via `class_name ProximitySensor`
# and `@icon("icon.svg")` in script.gd, avoiding duplicate custom type registration
# in Godot 4.x.

func _enter_tree() -> void:
	pass


func _exit_tree() -> void:
	pass
