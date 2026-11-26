extends Node2D

@onready var green := $GreenTank
@onready var red := $RedTank


func _physics_process(_delta: float) -> void:
	green.set_drive(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
	red.set_drive(_axis(KEY_DOWN, KEY_UP), _axis(KEY_LEFT, KEY_RIGHT))


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))
