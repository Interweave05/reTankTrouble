extends Node2D

@onready var green := $GreenTank
@onready var red := $RedTank
@onready var health_label: Label = $HUD/Health
@onready var controls_label: Label = $HUD/Controls

var _round_finished := false
var _guest_drive := Vector2i.ZERO
var _guest_drive_timeout := 0.0
var _guest_fire := false
var _ticks := 0
var _remote_shots := PackedVector2Array()
var _shot_display: Node2D


func _ready() -> void:
	GameSession.arena = self
	green.health_changed.connect(_on_health_changed)
	red.health_changed.connect(_on_health_changed)
	_update_health()
	if GameSession.is_online():
		_setup_online()


func _setup_online() -> void:
	if multiplayer.is_server():
		controls_label.text = "GREEN  WASD + SPACE     /     ESC Menu"
		return
	controls_label.text = "RED  WASD + SPACE     /     ESC Menu"
	green.set_physics_process(false)
	red.set_physics_process(false)
	_shot_display = Node2D.new()
	_shot_display.z_index = 1
	_shot_display.draw.connect(_draw_remote_shots)
	add_child(_shot_display)
	GameSession.ready_for_round.rpc_id(1, GameSession.epoch)


func _physics_process(delta: float) -> void:
	if GameSession.is_online():
		_step_online(delta)
	elif not _round_finished:
		_step_local()


func _step_local() -> void:
	green.set_drive(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
	red.set_drive(_axis(KEY_DOWN, KEY_UP), _axis(KEY_LEFT, KEY_RIGHT))
	if Input.is_action_just_pressed("green_fire"):
		green.try_fire()
	if Input.is_action_just_pressed("red_fire"):
		red.try_fire()


func _step_online(delta: float) -> void:
	var drive := Vector2i(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
	var fire := Input.is_action_just_pressed("green_fire")
	if multiplayer.is_server():
		if not _round_finished:
			green.set_drive(drive.x, drive.y)
			_guest_drive_timeout = maxf(0.0, _guest_drive_timeout - delta)
			if _guest_drive_timeout == 0.0:
				_guest_drive = Vector2i.ZERO
			red.set_drive(_guest_drive.x, _guest_drive.y)
			if fire:
				green.try_fire()
			if _guest_fire:
				red.try_fire()
				_guest_fire = false
		if GameSession.guest_ready and _ticks % 3 == 0:
			_publish_snapshot()
	elif not _round_finished:
		GameSession.drive_guest.rpc_id(1, GameSession.epoch, drive)
		if fire:
			GameSession.fire_guest.rpc_id(1, GameSession.epoch)
	_ticks += 1


func receive_guest_drive(drive: Vector2i) -> void:
	_guest_drive = drive
	_guest_drive_timeout = 0.25


func receive_guest_fire() -> void:
	_guest_fire = true


func _publish_snapshot() -> void:
	var tanks := PackedFloat32Array([
		green.position.x, green.position.y, green.rotation, green.health,
		red.position.x, red.position.y, red.rotation, red.health,
	])
	var shots := PackedVector2Array()
	for projectile: Node2D in get_tree().get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			shots.append(projectile.position)
	GameSession.show_snapshot.rpc_id(GameSession.guest_id, GameSession.epoch, tanks, shots)


func apply_snapshot(tanks: PackedFloat32Array, shots: PackedVector2Array) -> void:
	if tanks.size() != 8:
		return
	green.position = Vector2(tanks[0], tanks[1])
	green.rotation = tanks[2]
	green.take_damage(green.health - int(tanks[3]))
	red.position = Vector2(tanks[4], tanks[5])
	red.rotation = tanks[6]
	red.take_damage(red.health - int(tanks[7]))
	_remote_shots = shots
	_shot_display.queue_redraw()


func _draw_remote_shots() -> void:
	for shot in _remote_shots:
		_shot_display.draw_circle(shot, 3.0, Color("#292a26"), true, -1.0, true)


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	if event.physical_keycode == KEY_ESCAPE:
		GameSession.return_to_menu()
	elif _round_finished and event.physical_keycode == KEY_R:
		if not GameSession.is_online():
			get_tree().reload_current_scene()
		elif multiplayer.is_server():
			GameSession.rematch()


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
	if not GameSession.is_online():
		set_physics_process(false)
	green.set_physics_process(false)
	red.set_physics_process(false)
	get_tree().call_group("projectiles", "queue_free")

	var result: String
	if green.health == 0 and red.health == 0:
		result = "DRAW"
	elif green.health == 0:
		result = "RED WINS"
	else:
		result = "GREEN WINS"
	if GameSession.is_online() and not multiplayer.is_server():
		controls_label.text = result + "     /     Waiting for host     /     ESC Menu"
	else:
		controls_label.text = result + "     /     R Restart     /     ESC Menu"


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))
