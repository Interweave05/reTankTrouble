extends Node2D

@onready var green := $GreenTank
@onready var red := $RedTank
@onready var health_label: Label = $HUD/Health
@onready var controls_label: Label = $HUD/Controls

var _round_finished := false


func _ready() -> void:
	green.health_changed.connect(_on_health_changed)
	red.health_changed.connect(_on_health_changed)
	_update_health()


func _physics_process(_delta: float) -> void:
	green.set_drive(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
	red.set_drive(_axis(KEY_DOWN, KEY_UP), _axis(KEY_LEFT, KEY_RIGHT))
	if Input.is_action_just_pressed("green_fire"):
		green.try_fire()
	if Input.is_action_just_pressed("red_fire"):
		red.try_fire()


func _unhandled_key_input(event: InputEvent) -> void:
	if _round_finished and event is InputEventKey and event.pressed and not event.echo:
		if event.physical_keycode == KEY_R:
			get_tree().reload_current_scene()


func _on_health_changed(remaining: int) -> void:
	_update_health()
	if remaining == 0:
		_finish_round.call_deferred()


func _update_health() -> void:
	health_label.text = "GREEN  %d/%d         RED  %d/%d" % [
		green.health, green.max_health, red.health, red.max_health,
	]


func _finish_round() -> void:
	if _round_finished:
		return
	_round_finished = true
	set_physics_process(false)
	green.set_physics_process(false)
	red.set_physics_process(false)
	get_tree().call_group("projectiles", "queue_free")

	if green.health == 0 and red.health == 0:
		controls_label.text = "DRAW     /     R to restart"
	elif green.health == 0:
		controls_label.text = "RED WINS     /     R to restart"
	else:
		controls_label.text = "GREEN WINS     /     R to restart"


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))
