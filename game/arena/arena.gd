extends Node2D

const SNAPSHOT_INTERPOLATION_DELAY := 0.025
const SNAPSHOT_HISTORY_LIMIT := 4

@onready var green := $GreenTank
@onready var red := $RedTank
@onready var hud := $HUD

var _round_finished := false
var _host_confirmed := false
var _guest_confirmed := false
var _guest_drive := Vector2i.ZERO
var _guest_drive_timeout := 0.0
var _guest_fire := false
var _ticks := 0
var _remote_shots := PackedVector2Array()
var _shot_display: Node2D
var _snapshot_history: Array[Dictionary] = []

@onready var _round_countdown: Timer = $RoundCountdown


func _enter_tree() -> void:
	if not GameSession.series_active:
		return
	$GreenTank.max_health = GameSession.match_health
	$RedTank.max_health = GameSession.match_health
	$GreenTank.self_damage_enabled = GameSession.match_self_damage
	$RedTank.self_damage_enabled = GameSession.match_self_damage
	if GameSession.match_random_maze:
		var maze := $Maze
		maze.randomize_layout(
			$GreenTank.position - maze.position, $RedTank.position - maze.position,
			GameSession.maze_seed, GameSession.match_map_density,
		)


func _ready() -> void:
	GameSession.arena = self
	set_process(false)
	_round_countdown.timeout.connect(_request_next_round)
	hud.next_round_requested.connect(_request_next_round)
	green.health_changed.connect(_on_health_changed)
	red.health_changed.connect(_on_health_changed)
	hud.set_context(GameSession.is_online(), multiplayer.is_server(), GameSession.host_address)
	_update_health()
	if GameSession.is_online():
		_setup_online()


func _setup_online() -> void:
	if multiplayer.is_server():
		hud.set_status("等待玩家加入" if GameSession.room_discoverable else "搜索不可用，请通过 IP 加入")
		return
	green.set_physics_process(false)
	red.set_physics_process(false)
	set_process(true)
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


func _process(_delta: float) -> void:
	if GameSession.is_online() and not multiplayer.is_server():
		_update_remote_presentation()
	elif not _round_countdown.is_stopped():
		hud.set_round_countdown(ceili(_round_countdown.time_left))


func _step_local() -> void:
	if hud.guide_is_open():
		green.set_drive(0, 0)
		red.set_drive(0, 0)
		return
	green.set_drive(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
	red.set_drive(_axis(KEY_DOWN, KEY_UP), _axis(KEY_LEFT, KEY_RIGHT))
	if Input.is_action_just_pressed("green_fire"):
		green.try_fire()
	if Input.is_action_just_pressed("red_fire"):
		red.try_fire()


func _step_online(delta: float) -> void:
	if multiplayer.is_server():
		if not GameSession.guest_ready:
			return
		if _ticks == 0:
			hud.set_status("")
	var drive := Vector2i.ZERO
	var fire := false
	if not hud.guide_is_open():
		drive = Vector2i(_axis(KEY_S, KEY_W), _axis(KEY_A, KEY_D))
		fire = Input.is_action_just_pressed("green_fire")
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


func record_tank_distance(tank: Node, distance: float) -> void:
	GameSession.add_match_stat(tank == green, 0, distance)


func record_tank_shot(tank: Node) -> void:
	GameSession.add_match_stat(tank == green, 1, 1.0)


func record_tank_hit(shooter: Node, damage: int) -> void:
	GameSession.add_match_stat(shooter == green, 2, 1.0)
	GameSession.add_match_stat(shooter == green, 3, damage)


func record_wall_bounce(shooter: Node) -> void:
	GameSession.add_match_stat(shooter == green, 4, 1.0)


func _publish_snapshot() -> void:
	var tanks := PackedFloat32Array([
		green.position.x, green.position.y, green.rotation, green.health,
		red.position.x, red.position.y, red.rotation, red.health,
	])
	var shots := PackedVector2Array()
	for projectile: Node2D in get_tree().get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			shots.append(projectile.position)
	GameSession.show_snapshot.rpc_id(
		GameSession.guest_id, GameSession.epoch, tanks, shots, GameSession.match_stats,
	)


func apply_snapshot(
	tanks: PackedFloat32Array, shots: PackedVector2Array, stats: PackedFloat32Array,
) -> void:
	if tanks.size() != 8 or stats.size() != GameSession.MATCH_STATS_SIZE:
		return
	GameSession.match_stats = stats
	green.take_damage(green.health - int(tanks[3]))
	red.take_damage(red.health - int(tanks[7]))
	_snapshot_history.append({
		"time": Time.get_ticks_usec() * 0.000001,
		"tanks": tanks,
		"shots": shots,
	})
	if _snapshot_history.size() > SNAPSHOT_HISTORY_LIMIT:
		_snapshot_history.pop_front()
	_update_remote_presentation()


func _update_remote_presentation() -> void:
	if _snapshot_history.is_empty():
		return

	var target_time := Time.get_ticks_usec() * 0.000001 - SNAPSHOT_INTERPOLATION_DELAY
	var from: Dictionary = _snapshot_history[0]
	var to := from
	for index in range(1, _snapshot_history.size()):
		var next: Dictionary = _snapshot_history[index]
		if float(next["time"]) >= target_time:
			from = _snapshot_history[index - 1]
			to = next
			break
		to = next

	var duration := float(to["time"]) - float(from["time"])
	var blend := 1.0
	if duration > 0.0:
		blend = clampf((target_time - float(from["time"])) / duration, 0.0, 1.0)
	var from_tanks: PackedFloat32Array = from["tanks"]
	var to_tanks: PackedFloat32Array = to["tanks"]
	green.position = Vector2(
		lerpf(from_tanks[0], to_tanks[0], blend),
		lerpf(from_tanks[1], to_tanks[1], blend),
	)
	green.rotation = lerp_angle(from_tanks[2], to_tanks[2], blend)
	red.position = Vector2(
		lerpf(from_tanks[4], to_tanks[4], blend),
		lerpf(from_tanks[5], to_tanks[5], blend),
	)
	red.rotation = lerp_angle(from_tanks[6], to_tanks[6], blend)

	var from_shots: PackedVector2Array = from["shots"]
	var to_shots: PackedVector2Array = to["shots"]
	_remote_shots = PackedVector2Array()
	for index in range(to_shots.size()):
		_remote_shots.append(
			from_shots[index].lerp(to_shots[index], blend)
			if index < from_shots.size() else to_shots[index]
		)
	_shot_display.queue_redraw()


func _draw_remote_shots() -> void:
	for shot in _remote_shots:
		_shot_display.draw_circle(shot, 3.0, Color("#292a26"), true, -1.0, true)


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	if _round_finished and event.physical_keycode == KEY_R:
		_request_next_round()
	elif event.physical_keycode == KEY_F1:
		hud.toggle_guide()
	elif hud.guide_is_open():
		if event.physical_keycode == KEY_ESCAPE:
			hud.toggle_guide()
	elif event.physical_keycode == KEY_ESCAPE:
		GameSession.return_to_menu()


func _on_health_changed(remaining: int) -> void:
	_update_health()
	if remaining == 0:
		_finish_round.call_deferred()


func _update_health() -> void:
	hud.set_health(green.health, green.max_health, red.health, red.max_health)
	if GameSession.series_active:
		hud.set_score(GameSession.match_score, GameSession.match_round, GameSession.match_rounds)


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
		result = "本局平局"
	elif green.health == 0:
		result = "红方赢得本局"
	else:
		result = "绿方赢得本局"
	if GameSession.series_active:
		result = _record_series_result(result)
	var series_finished := GameSession.series_active and GameSession.match_round == GameSession.match_rounds
	var online := GameSession.is_online()
	hud.show_round_result(
		result, online, series_finished, GameSession.match_score, GameSession.match_stats,
	)
	if online:
		hud.set_next_round_votes(_host_confirmed, _guest_confirmed, multiplayer.is_server())
	elif not series_finished:
		_round_countdown.start()
		hud.set_round_countdown(ceili(_round_countdown.time_left))
		set_process(true)


func _record_series_result(result: String) -> String:
	if green.health > 0:
		GameSession.match_score.x += 1
	elif red.health > 0:
		GameSession.match_score.y += 1
	_update_health()
	if GameSession.match_round < GameSession.match_rounds:
		return result

	var score := GameSession.match_score
	if score.x > score.y:
		return "绿方赢得对战"
	if score.y > score.x:
		return "红方赢得对战"
	return "总比分打平"


func _request_next_round() -> void:
	if not _round_finished or not is_inside_tree():
		return
	if not GameSession.is_online():
		_round_countdown.stop()
		set_process(false)
		_advance_round()
	elif multiplayer.is_server():
		confirm_next_round(true)
	elif not _guest_confirmed:
		GameSession.confirm_guest_next_round.rpc_id(1, GameSession.epoch)


func confirm_next_round(from_host: bool) -> void:
	if not _round_finished or not GameSession.guest_ready:
		return
	if (_host_confirmed if from_host else _guest_confirmed):
		return
	apply_next_round_votes(_host_confirmed or from_host, _guest_confirmed or not from_host)
	GameSession.show_next_round_votes.rpc_id(
		GameSession.guest_id, GameSession.epoch, _host_confirmed, _guest_confirmed,
	)
	if _host_confirmed and _guest_confirmed:
		_advance_round.call_deferred()


func apply_next_round_votes(host: bool, guest: bool) -> void:
	_host_confirmed = host
	_guest_confirmed = guest
	if _round_finished:
		hud.set_next_round_votes(host, guest, multiplayer.is_server())


func _advance_round() -> void:
	if not is_inside_tree():
		return
	if GameSession.series_active:
		GameSession.next_round()
	elif not GameSession.is_online():
		get_tree().reload_current_scene()


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))
