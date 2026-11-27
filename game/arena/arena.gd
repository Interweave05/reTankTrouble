extends Node2D

const SNAPSHOT_INTERPOLATION_DELAY := 0.025
const SNAPSHOT_HISTORY_LIMIT := 4
const PREFERRED_SPAWN_GAP := 180.0
const LocalRoster := preload("res://arena/local_roster.gd")
const TankAI := preload("res://arena/tank_ai.gd")
const Tank := preload("res://tank/tank.gd")
const Maze := preload("res://arena/maze.gd")

@onready var green := $GreenTank
@onready var red := $RedTank
@onready var hud := $HUD
@onready var _maze: Maze = $Maze
@onready var _team_tanks: Array[Tank] = [$GreenTank, $RedTank, $YellowTank, $BlueTank]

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
var _controls := PackedInt32Array()
var _active_teams: Array[int] = []
var _active_tanks: Array[Tank] = []
var _bots: Dictionary[int, TankAI] = {}
var _pending_fire: Dictionary[int, bool] = {}

@onready var _round_countdown: Timer = $RoundCountdown


func _enter_tree() -> void:
	if GameSession.is_online():
		_controls = PackedInt32Array([LocalRoster.ControlMode.WASD, LocalRoster.ControlMode.ARROWS, 0, 0])
	else:
		_controls = GameSession.local_controls
	var tanks: Array[Tank] = [$GreenTank, $RedTank, $YellowTank, $BlueTank]
	for team in range(tanks.size()):
		var tank := tanks[team]
		tank.hull_color = LocalRoster.HULL_COLORS[team]
		if GameSession.series_active:
			tank.max_health = GameSession.match_health
			tank.self_damage_enabled = GameSession.match_self_damage
		if _controls[team] != LocalRoster.ControlMode.EMPTY:
			_active_teams.append(team)
			_active_tanks.append(tank)
	if GameSession.series_active and GameSession.match_random_maze:
		var maze: Maze = $Maze
		maze.randomize_layout(GameSession.maze_seed, GameSession.match_map_density)


func _ready() -> void:
	GameSession.arena = self
	set_process(false)
	_round_countdown.timeout.connect(_request_next_round)
	hud.next_round_requested.connect(_request_next_round)
	for team in range(_team_tanks.size()):
		var tank := _team_tanks[team]
		if _active_teams.has(team):
			tank.health_changed.connect(_on_health_changed)
		else:
			tank.hide()
			tank.set_physics_process(false)
			tank.disable_collision()
	var routes := _maze.build_routes(_active_tanks[0].get_turn_clearance())
	_randomize_spawns(routes)
	hud.set_context(GameSession.is_online(), multiplayer.is_server(), GameSession.host_address)
	hud.set_roster(_active_teams, _controls)
	_update_health()
	if GameSession.is_online():
		_setup_online()
	elif _controls.has(LocalRoster.ControlMode.AI):
		for team in _active_teams:
			if _controls[team] == LocalRoster.ControlMode.AI:
				_bots[team] = TankAI.new(_team_tanks[team], _maze, routes)


func _randomize_spawns(routes: AStar2D) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = GameSession.maze_seed ^ 0x53504157 if GameSession.series_active else randi()
	var point_ids := routes.get_point_ids()
	point_ids.sort()
	var available: Array[int] = []
	for id in point_ids:
		if not routes.get_point_connections(id).is_empty():
			available.append(id)
	if available.size() < _active_tanks.size():
		return

	var placed := PackedVector2Array()
	for tank in _active_tanks:
		var spaced: Array[int] = []
		for id in available:
			var point := routes.get_point_position(id)
			var too_close := false
			for spawn in placed:
				if point.distance_squared_to(spawn) < PREFERRED_SPAWN_GAP * PREFERRED_SPAWN_GAP:
					too_close = true
					break
			if not too_close:
				spaced.append(id)
		var choices := available if spaced.is_empty() else spaced
		var id := choices[rng.randi_range(0, choices.size() - 1)]
		available.erase(id)
		tank.global_position = routes.get_point_position(id)
		placed.append(tank.global_position)

		var exits := routes.get_point_connections(id)
		exits.sort()
		var exit_id := exits[rng.randi_range(0, exits.size() - 1)]
		tank.global_rotation = tank.global_position.angle_to_point(routes.get_point_position(exit_id))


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
		_step_local(delta)


func _process(_delta: float) -> void:
	if GameSession.is_online() and not multiplayer.is_server():
		_update_remote_presentation()
	elif not _round_countdown.is_stopped():
		hud.set_round_countdown(ceili(_round_countdown.time_left))


func _step_local(delta: float) -> void:
	if hud.guide_is_open():
		for tank in _active_tanks:
			tank.set_drive(0, 0)
		_pending_fire.clear()
		return
	for team in _active_teams:
		var tank := _team_tanks[team]
		if tank.health == 0:
			continue
		var mode := _controls[team]
		if mode == LocalRoster.ControlMode.AI:
			_bots[team].step(delta, _active_tanks)
		elif mode == LocalRoster.ControlMode.MOUSE:
			var aim := get_global_mouse_position() - tank.global_position
			var turn := wrapf(aim.angle() - tank.global_rotation, -PI, PI)
			var throttle := 0.0
			if Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT) \
					and aim.length_squared() > 400.0 and absf(turn) < 0.55:
				throttle = 1.0
			tank.set_drive(throttle, turn * 4.0 if aim.length_squared() > 4.0 else 0.0)
		else:
			var keys: Array = LocalRoster.KEY_BINDINGS[mode]
			tank.set_drive(_axis(keys[1], keys[0]), _axis(keys[2], keys[3]))
		if _pending_fire.has(team):
			tank.try_fire()
	_pending_fire.clear()


func _unhandled_input(event: InputEvent) -> void:
	if GameSession.is_online() or _round_finished or hud.guide_is_open():
		return
	for team in _active_teams:
		var mode := _controls[team]
		if mode == LocalRoster.ControlMode.MOUSE:
			if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
				_pending_fire[team] = true
		elif LocalRoster.KEY_BINDINGS.has(mode) and event is InputEventKey and event.pressed and not event.echo:
			if event.physical_keycode == LocalRoster.KEY_BINDINGS[mode][4]:
				_pending_fire[team] = true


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
	GameSession.add_match_stat(_team_tanks.find(tank), 0, distance)


func record_tank_shot(tank: Node) -> void:
	GameSession.add_match_stat(_team_tanks.find(tank), 1, 1.0)


func record_tank_hit(shooter: Node, damage: int) -> void:
	var team := _team_tanks.find(shooter)
	GameSession.add_match_stat(team, 2, 1.0)
	GameSession.add_match_stat(team, 3, damage)


func record_wall_bounce(shooter: Node) -> void:
	GameSession.add_match_stat(_team_tanks.find(shooter), 4, 1.0)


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
	if remaining != 0:
		return
	var survivors := 0
	for tank in _active_tanks:
		if tank.health > 0:
			survivors += 1
	if survivors <= 1:
		_finish_round.call_deferred()


func _update_health() -> void:
	for team in _active_teams:
		var tank := _team_tanks[team]
		hud.set_team_status(team, tank.health, tank.max_health, GameSession.match_score[team])
	hud.set_round(GameSession.match_round, GameSession.match_rounds)


func _finish_round() -> void:
	if _round_finished:
		return
	_round_finished = true
	if not GameSession.is_online():
		set_physics_process(false)
	var winner := -1
	for team in _active_teams:
		var tank := _team_tanks[team]
		tank.set_physics_process(false)
		if tank.health > 0:
			winner = team
	get_tree().call_group("projectiles", "queue_free")

	var result := "本局平局" if winner == -1 else "%s赢得本局" % LocalRoster.TEAM_NAMES[winner]
	if GameSession.series_active:
		result = _record_series_result(result, winner)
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


func _record_series_result(result: String, winner: int) -> String:
	var score := GameSession.match_score
	match winner:
		0:
			score.x += 1
		1:
			score.y += 1
		2:
			score.z += 1
		3:
			score.w += 1
	if winner >= 0:
		GameSession.match_score = score
	_update_health()
	if GameSession.match_round < GameSession.match_rounds:
		return result

	var leader := -1
	var best := -1
	for team in _active_teams:
		if score[team] > best:
			best = score[team]
			leader = team
		elif score[team] == best:
			leader = -1
	return "总比分打平" if leader == -1 else "%s赢得对战" % LocalRoster.TEAM_NAMES[leader]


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
