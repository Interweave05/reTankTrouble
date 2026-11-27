extends Node2D

const SNAPSHOT_INTERPOLATION_DELAY := 0.025
const SNAPSHOT_HISTORY_LIMIT := 4
const PREFERRED_SPAWN_GAP := 180.0
const MAX_SLOTS := 4
const LocalRoster := preload("res://arena/local_roster.gd")
const TankAI := preload("res://arena/tank_ai.gd")
const Tank := preload("res://tank/tank.gd")
const Maze := preload("res://arena/maze.gd")

@onready var hud := $HUD
@onready var _exit_confirm: ConfirmationDialog = $HUD/ExitConfirm
@onready var _maze: Maze = $Maze
@onready var _team_tanks: Array[Tank] = [$GreenTank, $RedTank, $YellowTank, $BlueTank]
@onready var _round_countdown: Timer = $RoundCountdown
@onready var _combat_audio := $CombatAudio

var _round_finished := false
var _paused_for_exit := false
var _waiting_for_players := false
var _round_result := ""
var _next_round_votes := PackedInt32Array([0, 0, 0, 0])
var _remote_drives: Array[Vector2] = [Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO]
var _remote_drive_timeout := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _remote_fire := PackedInt32Array([0, 0, 0, 0])
var _remote_shots := PackedVector2Array()
var _shot_display: Node2D
var _snapshot_history: Array[Dictionary] = []
var _controls := PackedInt32Array()
var _alliances := PackedInt32Array()
var _nicknames := PackedStringArray()
var _active_teams: Array[int] = []
var _active_tanks: Array[Tank] = []
var _bots: Dictionary[int, TankAI] = {}
var _pending_fire: Dictionary[int, bool] = {}
var _routes: AStar2D


func _enter_tree() -> void:
	if GameSession.is_online():
		_controls = GameSession.match_controls.duplicate()
		_alliances = GameSession.match_teams.duplicate()
		_nicknames = GameSession.match_nicknames.duplicate()
	else:
		_controls = GameSession.local_controls.duplicate()
		_alliances = GameSession.local_teams.duplicate()
	var tanks: Array[Tank] = [$GreenTank, $RedTank, $YellowTank, $BlueTank]
	for team in range(MAX_SLOTS):
		var tank := tanks[team]
		tank.hull_color = LocalRoster.HULL_COLORS[team]
		tank.alliance = _alliances[team]
		if GameSession.series_active:
			tank.max_health = GameSession.match_health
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
	_exit_confirm.confirmed.connect(GameSession.return_to_menu, CONNECT_DEFERRED)
	_exit_confirm.visibility_changed.connect(_resume_after_exit_dialog)
	for team in range(_team_tanks.size()):
		var tank := _team_tanks[team]
		if _active_teams.has(team):
			tank.health_changed.connect(_on_health_changed)
			tank.destroyed.connect(_on_tank_destroyed.bind(tank))
		else:
			tank.hide()
			tank.set_physics_process(false)
			tank.disable_collision()
	if _active_tanks.is_empty():
		return
	_routes = _maze.build_routes(_active_tanks[0].get_turn_clearance())
	_randomize_spawns(_routes)
	hud.set_context(GameSession.is_online())
	hud.set_roster(_active_teams, _controls, _alliances, _nicknames)
	_update_health()
	if not GameSession.is_online() or multiplayer.is_server():
		_create_bots()
	if GameSession.is_online():
		_setup_online()


func _create_bots() -> void:
	for team in _active_teams:
		if _controls[team] == LocalRoster.ControlMode.AI and not _bots.has(team):
			_bots[team] = TankAI.new(_team_tanks[team], _maze, _routes)


func refresh_online_configuration() -> void:
	if not GameSession.is_online():
		return
	_controls = GameSession.match_controls.duplicate()
	_nicknames = GameSession.match_nicknames.duplicate()
	if multiplayer.is_server():
		_create_bots()
	hud.set_roster(_active_teams, _controls, _alliances, _nicknames)
	_update_health()
	if _round_finished:
		_show_result()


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
		_waiting_for_players = not GameSession.all_players_ready()
		if _waiting_for_players:
			hud.set_status("正在等待玩家加载地图…")
		return
	for tank in _active_tanks:
		tank.set_physics_process(false)
	set_process(true)
	_shot_display = Node2D.new()
	_shot_display.z_index = 1
	_shot_display.draw.connect(_draw_remote_shots)
	add_child(_shot_display)
	GameSession.ready_for_round.rpc_id(1, GameSession.epoch, GameSession.local_slot)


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
	if _controls_blocked():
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
		else:
			var drive := _read_drive(team)
			tank.set_drive(drive.x, drive.y)
		if _pending_fire.has(team):
			tank.try_fire()
	_pending_fire.clear()


func _unhandled_input(event: InputEvent) -> void:
	if _round_finished or _controls_blocked():
		return
	if GameSession.is_online():
		var slot := GameSession.local_slot
		if slot >= 0 and _is_fire_event(event, _controls[slot]):
			_pending_fire[slot] = true
		return
	for team in _active_teams:
		if _is_fire_event(event, _controls[team]):
			_pending_fire[team] = true


func _is_fire_event(event: InputEvent, mode: int) -> bool:
	if mode == LocalRoster.ControlMode.MOUSE:
		return event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_RIGHT
	return LocalRoster.KEY_BINDINGS.has(mode) and event is InputEventKey and event.pressed \
		and not event.echo and event.physical_keycode == LocalRoster.KEY_BINDINGS[mode][4]


func _step_online(delta: float) -> void:
	if multiplayer.is_server():
		if _waiting_for_players:
			if not GameSession.all_players_ready():
				_pending_fire.clear()
				return
			_waiting_for_players = false
			hud.set_status("")
		if not _round_finished:
			for team in _active_teams:
				var tank := _team_tanks[team]
				if tank.health == 0:
					continue
				var mode := _controls[team]
				if mode == LocalRoster.ControlMode.AI and _bots.has(team):
					_bots[team].step(delta, _active_tanks)
				elif team == GameSession.local_slot:
					_set_online_local_drive(tank, team)
				else:
					_remote_drive_timeout[team] = maxf(0.0, _remote_drive_timeout[team] - delta)
					var drive := _remote_drives[team] if _remote_drive_timeout[team] > 0.0 else Vector2.ZERO
					tank.set_drive(drive.x, drive.y)
					if _remote_fire[team] == 1:
						tank.try_fire()
						_remote_fire[team] = 0
			_publish_snapshot()
	else:
		if not _round_finished:
			var slot := GameSession.local_slot
			if slot >= 0 and slot < MAX_SLOTS:
				var drive := _read_drive(slot)
				GameSession.drive_player.rpc_id(1, GameSession.epoch, slot, drive)
				if _pending_fire.has(slot) and not _controls_blocked():
					GameSession.fire_player.rpc_id(1, GameSession.epoch, slot)
	_pending_fire.clear()


func _set_online_local_drive(tank: Tank, team: int) -> void:
	var drive := _read_drive(team)
	tank.set_drive(drive.x, drive.y)
	if _pending_fire.has(team) and not _controls_blocked():
		tank.try_fire()


func _read_drive(team: int) -> Vector2:
	if _controls_blocked() or team < 0 or team >= _controls.size():
		return Vector2.ZERO
	var mode := _controls[team]
	if mode == LocalRoster.ControlMode.MOUSE:
		var tank := _team_tanks[team]
		var aim := get_global_mouse_position() - tank.global_position
		var turn := wrapf(aim.angle() - tank.global_rotation, -PI, PI)
		var following := Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) \
				and aim.length_squared() > 400.0
		var reversing := following and Input.is_physical_key_pressed(KEY_S)
		var throttle := (-1.0 if reversing else 1.0) if following else 0.0
		var steering := clampf(turn * 4.0, -1.0, 1.0) if following else 0.0
		return Vector2(throttle, steering)
	if not LocalRoster.KEY_BINDINGS.has(mode):
		return Vector2.ZERO
	var keys: Array = LocalRoster.KEY_BINDINGS[mode]
	return Vector2(_axis(keys[1], keys[0]), _axis(keys[2], keys[3]))


func receive_remote_drive(slot: int, drive: Vector2) -> void:
	if _round_finished or slot < 0 or slot >= MAX_SLOTS:
		return
	_remote_drives[slot] = drive
	_remote_drive_timeout[slot] = 0.25


func receive_remote_fire(slot: int) -> void:
	if not _round_finished and GameSession.all_players_ready() and slot >= 0 and slot < MAX_SLOTS:
		_remote_fire[slot] = 1


func record_tank_distance(tank: Node, distance: float) -> void:
	GameSession.add_match_stat(_team_tanks.find(tank), 0, distance)


func record_tank_shot(tank: Node) -> void:
	var team := _team_tanks.find(tank)
	GameSession.add_match_stat(team, 1, 1.0)
	_combat_audio.play_fire(tank.global_position, team)
	if GameSession.is_online() and multiplayer.is_server():
		for peer_id in GameSession.ready_guests():
			GameSession.show_shot_sound.rpc_id(peer_id, GameSession.epoch, team)


func play_remote_fire_sound(team: int) -> void:
	if team < 0 or team >= MAX_SLOTS:
		return
	_combat_audio.play_fire(_team_tanks[team].global_position, team)


func record_tank_hit(shooter: Node, damage: int) -> void:
	var team := _team_tanks.find(shooter)
	GameSession.add_match_stat(team, 2, 1.0)
	GameSession.add_match_stat(team, 3, damage)


func record_wall_bounce(shooter: Node) -> void:
	GameSession.add_match_stat(_team_tanks.find(shooter), 4, 1.0)


func can_damage(shooter: Object, target: Object) -> bool:
	var source_tank := shooter as Tank
	var target_tank := target as Tank
	if source_tank == null or target_tank == null:
		return true
	if source_tank == target_tank:
		return true
	if source_tank.alliance == target_tank.alliance:
		return GameSession.match_team_damage
	return true


func _tank_snapshot() -> PackedFloat32Array:
	var tanks := PackedFloat32Array()
	for tank in _team_tanks:
		tanks.append(tank.position.x)
		tanks.append(tank.position.y)
		tanks.append(tank.rotation)
		tanks.append(tank.health)
	return tanks


func _publish_snapshot() -> void:
	var guests := GameSession.ready_guests()
	if guests.is_empty():
		return
	var tanks := _tank_snapshot()
	var shots := PackedVector2Array()
	for projectile: Node2D in get_tree().get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			shots.append(projectile.position)
	for peer_id in guests:
		GameSession.show_snapshot.rpc_id(peer_id, GameSession.epoch, tanks, shots)


func apply_snapshot(tanks: PackedFloat32Array, shots: PackedVector2Array) -> void:
	if _round_finished or tanks.size() != MAX_SLOTS * 4:
		return
	_snapshot_history.append({
		"time": Time.get_ticks_usec() * 0.000001,
		"tanks": tanks,
		"shots": shots,
	})
	if _snapshot_history.size() > SNAPSHOT_HISTORY_LIMIT:
		_snapshot_history.pop_front()
	_update_remote_presentation()
	_apply_health(tanks)


func _apply_health(tanks: PackedFloat32Array) -> void:
	for team in _active_teams:
		var tank := _team_tanks[team]
		tank.take_damage(tank.health - int(tanks[team * 4 + 3]))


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
	for team in range(MAX_SLOTS):
		var base := team * 4
		_team_tanks[team].position = Vector2(
			lerpf(from_tanks[base], to_tanks[base], blend),
			lerpf(from_tanks[base + 1], to_tanks[base + 1], blend)
		)
		_team_tanks[team].rotation = lerp_angle(from_tanks[base + 2], to_tanks[base + 2], blend)
	var from_shots: PackedVector2Array = from["shots"]
	var to_shots: PackedVector2Array = to["shots"]
	_remote_shots = PackedVector2Array()
	for index in range(to_shots.size()):
		_remote_shots.append(
			from_shots[index].lerp(to_shots[index], blend)
			if index < from_shots.size() else to_shots[index]
		)
	if is_instance_valid(_shot_display):
		_shot_display.queue_redraw()


func _draw_remote_shots() -> void:
	for shot in _remote_shots:
		_shot_display.draw_circle(shot, 3.0, Color("#292a26"), true, -1.0, true)


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo or _exit_confirm.visible:
		return
	if _round_finished and event.physical_keycode == KEY_R:
		_request_next_round()
	elif event.physical_keycode == KEY_F1:
		hud.toggle_guide()
	elif hud.guide_is_open():
		if event.physical_keycode == KEY_ESCAPE:
			hud.toggle_guide()
	elif event.physical_keycode == KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		_show_exit_confirm()


func _controls_blocked() -> bool:
	return hud.guide_is_open() or _exit_confirm.visible


func _show_exit_confirm() -> void:
	_pending_fire.clear()
	if not GameSession.is_online():
		_exit_confirm.dialog_text = "退出后将返回主菜单，当前对局进度会丢失。"
		_paused_for_exit = true
		get_tree().paused = true
	elif multiplayer.is_server():
		_exit_confirm.dialog_text = "退出后房间将关闭，其他玩家会断开连接。"
	else:
		_exit_confirm.dialog_text = "确定退出当前联机对局并返回主菜单？"
	_exit_confirm.popup_centered()
	_exit_confirm.get_cancel_button().grab_focus()


func _resume_after_exit_dialog() -> void:
	if _paused_for_exit and not _exit_confirm.visible:
		_paused_for_exit = false
		get_tree().paused = false


func _on_tank_destroyed(tank: Tank) -> void:
	_combat_audio.play_explosion(tank.global_position)


func _on_health_changed(remaining: int) -> void:
	_update_health()
	if remaining != 0 or (GameSession.is_online() and not multiplayer.is_server()):
		return
	if _living_alliances().size() <= 1:
		_finish_round.call_deferred()


func _living_alliances() -> Array[int]:
	var living: Array[int] = []
	for slot in _active_teams:
		if _team_tanks[slot].health > 0 and not living.has(_alliances[slot]):
			living.append(_alliances[slot])
	return living


func _update_health() -> void:
	for team in _active_teams:
		var alliance := _alliances[team]
		hud.set_team_status(team, _team_tanks[team].health, _team_tanks[team].max_health, GameSession.match_score[alliance])
	hud.set_round(GameSession.match_round, GameSession.match_rounds)


func _finish_round() -> void:
	if _round_finished:
		return
	_round_finished = true
	if not GameSession.is_online():
		set_physics_process(false)
	for tank in _active_tanks:
		tank.set_physics_process(false)
	get_tree().call_group("projectiles", "queue_free")
	var living_alliances := _living_alliances()
	var winner := living_alliances[0] if living_alliances.size() == 1 else -1
	_round_result = "本局平局" if winner < 0 else "%s赢得本局" % LocalRoster.ALLIANCE_NAMES[winner]
	if GameSession.series_active:
		_round_result = _record_series_result(_round_result, winner)
	_show_result()
	if GameSession.is_online():
		for peer_id in GameSession.ready_guests():
			sync_round_result(peer_id)
	elif GameSession.match_round < GameSession.match_rounds:
		_round_countdown.start()
		hud.set_round_countdown(ceili(_round_countdown.time_left))
		set_process(true)


func sync_round_result(peer_id: int) -> void:
	if _round_finished:
		GameSession.show_round_result.rpc_id(
			peer_id, GameSession.epoch, _round_result, GameSession.match_score, GameSession.match_stats, _tank_snapshot()
		)


func apply_round_result(result: String, score: Vector4i, stats: PackedFloat32Array, tanks: PackedFloat32Array) -> void:
	if _round_finished or tanks.size() != MAX_SLOTS * 4:
		return
	_round_finished = true
	_round_result = result
	GameSession.match_score = score
	GameSession.match_stats = stats
	_snapshot_history.clear()
	_snapshot_history.append({"time": Time.get_ticks_usec() * 0.000001, "tanks": tanks, "shots": PackedVector2Array()})
	_update_remote_presentation()
	_apply_health(tanks)
	_update_health()
	_show_result()


func _show_result() -> void:
	var series_finished := GameSession.series_active and GameSession.match_round == GameSession.match_rounds
	hud.show_round_result(_round_result, GameSession.is_online(), series_finished, GameSession.match_score, GameSession.match_stats)
	if GameSession.is_online():
		hud.set_next_round_votes(_next_round_votes, GameSession.local_slot)


func _record_series_result(result: String, winner: int) -> String:
	var score := GameSession.match_score
	if winner >= 0:
		score[winner] += 1
		GameSession.match_score = score
	_update_health()
	if GameSession.match_round < GameSession.match_rounds:
		return result
	var occupied: Array[int] = []
	for team in _active_teams:
		if not occupied.has(_alliances[team]):
			occupied.append(_alliances[team])
	var leader := -1
	var best := -1
	for alliance in occupied:
		var current := score[alliance]
		if current > best:
			best = current
			leader = alliance
		elif current == best:
			leader = -1
	return "总比分打平" if leader == -1 else "%s赢得对战" % LocalRoster.ALLIANCE_NAMES[leader]


func _request_next_round() -> void:
	if not _round_finished or not is_inside_tree() or _exit_confirm.visible:
		return
	if not GameSession.is_online():
		_round_countdown.stop()
		set_process(false)
		_advance_round()
	elif multiplayer.is_server():
		confirm_next_round(GameSession.local_slot)
	elif GameSession.local_slot >= 0 and _next_round_votes[GameSession.local_slot] == 0:
		GameSession.request_next_round.rpc_id(1, GameSession.epoch, GameSession.local_slot)


func confirm_next_round(slot: int) -> void:
	if _round_finished and multiplayer.is_server():
		GameSession.set_round_vote(slot)


func apply_next_round_votes(votes: PackedInt32Array) -> void:
	_next_round_votes = PackedInt32Array([0, 0, 0, 0])
	for index in range(mini(votes.size(), MAX_SLOTS)):
		_next_round_votes[index] = votes[index]
	if _round_finished:
		hud.set_next_round_votes(_next_round_votes, GameSession.local_slot)


func advance_from_network() -> void:
	if _round_finished and multiplayer.is_server():
		_round_finished = false
		_advance_round()


func _advance_round() -> void:
	if not is_inside_tree():
		return
	if GameSession.series_active:
		GameSession.next_round()
	elif not GameSession.is_online():
		get_tree().reload_current_scene()


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))


func _exit_tree() -> void:
	if _paused_for_exit:
		get_tree().paused = false
	if GameSession.arena == self:
		GameSession.arena = null
