extends Node2D

const SNAPSHOT_INTERPOLATION_DELAY := 0.025
const SNAPSHOT_HISTORY_LIMIT := 4
const PREFERRED_SPAWN_GAP := 180.0
const EXTERNAL_FRAME_CACHE_SECONDS := 0.05
const MAX_SLOTS := 4
const MAX_COMBAT_EVENTS := 128
const LocalRoster := preload("res://arena/local_roster.gd")
const TankAI := preload("res://arena/tank_ai.gd")
const Tank := preload("res://tank/tank.gd")
const Maze := preload("res://arena/maze.gd")
const Bullet := preload("res://projectile/bullet.gd")

@onready var hud := $HUD
@onready var _exit_confirm: ConfirmationDialog = $HUD/ExitConfirm
@onready var _maze: Maze = $Maze
@onready var _team_tanks: Array[Tank] = [$GreenTank, $RedTank, $YellowTank, $BlueTank]
@onready var _round_countdown: Timer = $RoundCountdown
@onready var _combat_audio := $CombatAudio

var _round_finished := false
var _rl_round_change_pending := false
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
var _external_frame_cache: Dictionary = {}
var _external_frame_cached_at := -1.0
var _spawn_states: Array[Dictionary] = []
var _combat_events: Array[Dictionary] = []
var _combat_event_id := 0
var _blocked_fire_attempts := PackedInt32Array([0, 0, 0, 0])
var _round_ammo := PackedInt32Array([0, 0, 0, 0])
var _rl_unresolved_shots := PackedInt32Array([0, 0, 0, 0])
var _rl_step_actions: Dictionary = {}
var _rl_ticks_remaining := 0
var _rl_streaming := false
var _rl_simulation_tick := 0


func _enter_tree() -> void:
	GameSession.apply_runtime_time_scale()
	_combat_events.clear()
	_combat_event_id = 0
	_blocked_fire_attempts.fill(0)
	if GameSession.is_online():
		_controls = GameSession.match_controls.duplicate()
		_alliances = GameSession.match_teams.duplicate()
		_nicknames = GameSession.match_nicknames.duplicate()
	elif GameSession.local_rl_training:
		_controls = GameSession.rl_controls.duplicate()
		_alliances = GameSession.rl_teams.duplicate()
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
			if GameSession.local_rl_training:
				_round_ammo[team] = GameSession.RL_AMMO_PER_TANK
	if GameSession.series_active and GameSession.match_random_maze:
		var maze: Maze = $Maze
		maze.randomize_layout(GameSession.maze_seed, GameSession.match_map_density)


func _ready() -> void:
	GameSession.arena = self
	if not external_agent_slots().is_empty() and is_instance_valid(GameSession.external_agent_server):
		GameSession.external_agent_server.attach_arena(self)
	if is_instance_valid(GameSession.rl_training_server) and not rl_training_slots().is_empty():
		GameSession.rl_training_server.attach_arena(self)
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
			if GameSession.local_rl_training:
				tank.set_physics_process(false)
		else:
			tank.hide()
			tank.set_physics_process(false)
			tank.disable_collision()
	if _active_tanks.is_empty():
		return
	_routes = _maze.build_routes(_active_tanks[0].get_turn_clearance())
	_randomize_spawns(_routes)
	_capture_spawn_states()
	hud.set_context(GameSession.is_online(), GameSession.local_rl_training)
	hud.set_roster(_active_teams, _controls, _alliances, _nicknames)
	_update_health()
	if (
		not external_agent_slots().is_empty()
		and is_instance_valid(GameSession.external_agent_server)
		and not GameSession.external_agent_server.is_listening()
	):
		hud.set_status("外部 AI 接口无法启动，请检查 TCP 端口 %d。" % 27044)
	elif (
		not rl_training_slots().is_empty()
		and is_instance_valid(GameSession.rl_training_server)
		and not GameSession.rl_training_server.is_listening()
	):
		hud.set_status("强化学习接口无法启动，请检查本机 TCP 端口 %d。" % 27045)
	if not GameSession.is_online() or multiplayer.is_server():
		_create_bots()
	if GameSession.is_online():
		_setup_online()


func _create_bots() -> void:
	for team in _active_teams:
		if _controls[team] in [LocalRoster.ControlMode.AI, LocalRoster.ControlMode.RL] and not _bots.has(team):
			_bots[team] = TankAI.new(_team_tanks[team], _maze, _routes)


func external_agent_slots() -> PackedInt32Array:
	var slots := PackedInt32Array()
	if GameSession.is_online() and not multiplayer.is_server():
		return slots
	for team in _active_teams:
		if _controls[team] == LocalRoster.ControlMode.EXTERNAL:
			slots.append(team)
	return slots


func external_agent_team(slot: int) -> int:
	return _alliances[slot] if slot >= 0 and slot < _alliances.size() else -1


func rl_training_slots() -> PackedInt32Array:
	var slots := PackedInt32Array()
	# 强化学习训练接口只服务本地对局，远程联机由权威主机推进 AI 或玩家控制。
	if GameSession.is_online():
		return slots
	for team in _active_teams:
		if _controls[team] == LocalRoster.ControlMode.RL:
			slots.append(team)
	return slots


func rl_training_team(slot: int) -> int:
	return _alliances[slot] if slot >= 0 and slot < _alliances.size() else -1


func start_rl_step(actions: Dictionary) -> bool:
	if _round_finished or _rl_round_change_pending or _rl_streaming or _rl_ticks_remaining > 0:
		return false
	_rl_step_actions = actions
	_rl_ticks_remaining = GameSession.RL_STEP_TICKS
	return true


func rl_step_running() -> bool:
	return _rl_ticks_remaining > 0


func stop_rl_step() -> void:
	_rl_ticks_remaining = 0
	_rl_step_actions = {}


func set_rl_streaming(enabled: bool) -> void:
	_rl_streaming = enabled


func request_rl_next_round(slot: int, restart: bool) -> bool:
	if GameSession.is_online() or not rl_training_slots().has(slot):
		return false
	if (not restart and not _round_finished) or _controls_blocked() or _rl_round_change_pending:
		return false
	_rl_round_change_pending = true
	_advance_round.call_deferred()
	return true


func rl_training_observation(slot: int, include_frame: bool) -> Dictionary:
	if not rl_training_slots().has(slot) or slot < 0 or slot >= _team_tanks.size():
		return {}

	var projectiles: Array[Dictionary] = _rl_projectile_states()
	var phase := _rl_phase()
	var tanks: Array[Dictionary] = []
	for team in range(MAX_SLOTS):
		tanks.append(_rl_tank_state(team, phase == "running"))
	var stats: Array[Dictionary] = []
	var stat_names := ["movement_distance", "shots_fired", "hits", "damage_dealt", "wall_bounces"]
	for team in range(MAX_SLOTS):
		var values: Dictionary = {}
		for stat_index in range(stat_names.size()):
			var match_index := team * stat_names.size() + stat_index
			values[stat_names[stat_index]] = (
				float(GameSession.match_stats[match_index])
				if match_index >= 0 and match_index < GameSession.match_stats.size()
				else 0.0
			)
		values["blocked_fire_attempts"] = float(_blocked_fire_attempts[team])
		values["wall_blocked_distance"] = _team_tanks[team].get_wall_blocked_distance()
		values["wall_contacts"] = _team_tanks[team].get_wall_contacts()
		values["unresolved_shots"] = _rl_unresolved_shots[team]
		stats.append({"slot": team, "values": values})

	var scores: Array[Dictionary] = []
	for alliance in range(LocalRoster.ALLIANCE_NAMES.size()):
		scores.append({
			"alliance": alliance,
			"name": LocalRoster.ALLIANCE_NAMES[alliance],
			"score": GameSession.match_score[alliance],
		})

	var observation := {
		"server_time": Time.get_ticks_msec() / 1000.0,
		"physics_tick": _rl_simulation_tick,
		"physics_hz": roundi(1.0 / GameSession.rl_physics_delta()),
		"time_scale": GameSession.local_rl_speed if GameSession.local_rl_training else 1.0,
		"phase": phase,
		"self_slot": slot,
		"match": {
			"mode": "local" if not GameSession.is_online() else ("remote_host" if multiplayer.is_server() else "remote_guest"),
			"series_active": GameSession.series_active,
			"round": GameSession.match_round,
			"rounds": GameSession.match_rounds,
			"training_round": GameSession.rl_training_round if GameSession.local_rl_training else 0,
			"target_rounds": GameSession.rl_target_rounds if GameSession.local_rl_training else 0,
			"map_seed": GameSession.maze_seed,
			"random_maze": GameSession.match_random_maze,
			"map_density": GameSession.match_map_density,
			"health": GameSession.match_health,
			"team_damage": GameSession.match_team_damage,
			"self_damage": true,
			"projectile_count": projectiles.size(),
			"ammo_per_tank": GameSession.RL_AMMO_PER_TANK,
			"active_slots": _active_teams.duplicate(),
			"living_alliances": _living_alliances(),
			"waiting_for_players": _waiting_for_players,
			"controls_blocked": _controls_blocked(),
			"round_finished": _round_finished,
			"series_finished": GameSession.series_active and GameSession.match_round == GameSession.match_rounds and _round_finished,
			"round_countdown_remaining": maxf(0.0, _round_countdown.time_left),
			"round_result": _round_result,
			"next_round_votes": Array(_next_round_votes),
			"scores": scores,
			"statistics": stats,
			"combat_projectile_ids": true,
			"combat_events": _combat_events.duplicate(true),
		},
		"world": external_agent_map_snapshot(),
		"spawn_points": _spawn_states.duplicate(true),
		"tanks": tanks,
		"projectiles": projectiles,
	}
	if include_frame:
		var frame := _external_frame_snapshot()
		if not frame.is_empty():
			observation["frame"] = frame
	return observation


func _rl_phase() -> String:
	if _round_finished:
		return "round_finished"
	if _waiting_for_players:
		return "waiting_for_players"
	if _controls_blocked():
		return "paused"
	return "running"


func _rl_tank_state(slot: int, round_running: bool) -> Dictionary:
	var tank := _team_tanks[slot]
	var active := _active_teams.has(slot)
	var cooldown := tank.get_fire_cooldown()
	var mode := int(_controls[slot]) if slot < _controls.size() else LocalRoster.ControlMode.EMPTY
	var alliance := int(_alliances[slot]) if slot < _alliances.size() else -1
	var nickname := _nicknames[slot] if slot < _nicknames.size() else ""
	var drive := tank.get_drive_command()
	return {
		"slot": slot,
		"active": active,
		"team": LocalRoster.TEAM_NAMES[slot],
		"alliance": alliance,
		"alliance_name": LocalRoster.ALLIANCE_NAMES[alliance] if alliance >= 0 and alliance < LocalRoster.ALLIANCE_NAMES.size() else "",
		"nickname": nickname,
		"control_mode": mode,
		"control_name": LocalRoster.CONTROL_NAMES[mode] if mode >= 0 and mode < LocalRoster.CONTROL_NAMES.size() else "",
		"automated": mode == LocalRoster.ControlMode.AI \
			or mode == LocalRoster.ControlMode.EXTERNAL \
			or mode == LocalRoster.ControlMode.RL,
		"position": [tank.global_position.x, tank.global_position.y],
		"rotation": tank.global_rotation,
		"velocity": [tank.get_actual_velocity().x, tank.get_actual_velocity().y],
		"health": tank.health,
		"max_health": tank.max_health,
		"alive": active and tank.health > 0,
		"visible": tank.visible,
		"physics_enabled": active and tank.health > 0 and not _round_finished,
		"collision_enabled": tank.collision_layer != 0,
		"fire_cooldown": cooldown,
		"ammo_remaining": _round_ammo[slot],
		"can_fire": round_running and active and tank.health > 0 and cooldown <= 0.0 and _round_ammo[slot] > 0,
		"drive_command": {"throttle": drive.x, "steering": drive.y},
		"motion": tank.get_agent_motion_profile(),
	}


func _rl_projectile_states() -> Array[Dictionary]:
	var projectiles: Array[Dictionary] = []
	for projectile: Node in get_tree().get_nodes_in_group("projectiles"):
		if projectile.is_queued_for_deletion() or not projectile.has_method("get_state"):
			continue
		var state_value: Variant = projectile.call("get_state")
		if not (state_value is Dictionary):
			continue
		var state: Dictionary = state_value
		var shooter_instance_id := int(state.get("shooter_instance_id", 0))
		var shooter_slot := -1
		for slot in range(_team_tanks.size()):
			if _team_tanks[slot].get_instance_id() == shooter_instance_id:
				shooter_slot = slot
				break
		state["shooter_slot"] = shooter_slot
		projectiles.append(state)
	return projectiles


func _capture_spawn_states() -> void:
	_spawn_states.clear()
	for slot in _active_teams:
		var tank := _team_tanks[slot]
		_spawn_states.append({
			"slot": slot,
			"position": [tank.global_position.x, tank.global_position.y],
			"rotation": tank.global_rotation,
		})


func external_agent_map_snapshot() -> Dictionary:
	var walls: Array[Array] = []
	var maze_origin := _maze.position
	var half := _maze.wall_width * 0.5
	for index in range(0, _maze.wall_points.size() - 1, 2):
		var start: Vector2 = maze_origin + _maze.wall_points[index]
		var finish: Vector2 = maze_origin + _maze.wall_points[index + 1]
		walls.append([start.x, start.y, finish.x, finish.y])
	var top_left := maze_origin + Vector2(-half, -half)
	var top_right := maze_origin + Vector2(_maze.size.x + half, -half)
	var bottom_right := maze_origin + _maze.size + Vector2(half, half)
	var bottom_left := maze_origin + Vector2(-half, _maze.size.y + half)
	walls.append([top_left.x, top_left.y, top_right.x, top_right.y])
	walls.append([top_right.x, top_right.y, bottom_right.x, bottom_right.y])
	walls.append([bottom_right.x, bottom_right.y, bottom_left.x, bottom_left.y])
	walls.append([bottom_left.x, bottom_left.y, top_left.x, top_left.y])
	var vehicle_profile: Dictionary = {}
	if not _active_tanks.is_empty():
		vehicle_profile = _active_tanks[0].get_agent_motion_profile()
	return {
		"coordinate_space": "arena_pixels_y_down",
		"angle_unit": "radians",
		"origin": [maze_origin.x, maze_origin.y],
		"width": _maze.size.x,
		"height": _maze.size.y,
		"wall_width": _maze.wall_width,
		"walls": walls,
		"vehicle": vehicle_profile,
		"projectile": {
			"collision_radius": Bullet.RADIUS,
			"speed": Bullet.SPEED,
			"lifetime": Bullet.LIFETIME,
			"max_bounces": Bullet.MAX_BOUNCES,
			"damage": Bullet.DAMAGE,
		},
	}


func external_agent_observation(slot: int, include_frame: bool) -> Dictionary:
	if not external_agent_slots().has(slot) or slot < 0 or slot >= _team_tanks.size():
		return {}
	var tank := _team_tanks[slot]
	var drive := tank.get_drive_command()
	var phase := "running"
	if _round_finished:
		phase = "round_finished"
	elif _waiting_for_players:
		phase = "waiting_for_players"
	elif _controls_blocked():
		phase = "paused"
	var observation := {
		"server_time": Time.get_ticks_msec() / 1000.0,
		"physics_tick": Engine.get_physics_frames(),
		"phase": phase,
		"game": {
			"round": GameSession.match_round,
			"rounds": GameSession.match_rounds,
			"team_damage": GameSession.match_team_damage,
		},
		"self": {
			"slot": slot,
			"team": _alliances[slot],
			"position": [tank.position.x, tank.position.y],
			"rotation": tank.rotation,
			"velocity": [tank.get_actual_velocity().x, tank.get_actual_velocity().y],
			"health": tank.health,
			"max_health": tank.max_health,
			"alive": tank.health > 0,
			"fire_cooldown": tank.get_fire_cooldown(),
			"control": {"throttle": drive.x, "steering": drive.y},
		},
	}
	if include_frame:
		var frame := _external_frame_snapshot()
		if not frame.is_empty():
			observation["frame"] = frame
	return observation


func _external_frame_snapshot() -> Dictionary:
	if DisplayServer.get_name() == "headless":
		return {}
	var now := Time.get_ticks_msec() / 1000.0
	if not _external_frame_cache.is_empty() \
			and now - _external_frame_cached_at < EXTERNAL_FRAME_CACHE_SECONDS:
		return _external_frame_cache
	var viewport := get_viewport()
	var viewport_size := viewport.get_visible_rect().size
	var image := viewport.get_texture().get_image()
	if viewport_size.x <= 0.0 or viewport_size.y <= 0.0 or image == null or image.is_empty():
		return {}
	var render_scale := Vector2(image.get_width(), image.get_height()) / viewport_size
	var canvas_transform := viewport.get_canvas_transform()
	var screen_top_left := (canvas_transform * _maze.to_global(Vector2.ZERO)) * render_scale
	var screen_bottom_right := (canvas_transform * _maze.to_global(_maze.size)) * render_scale
	var crop_start := Vector2i(
		floori(minf(screen_top_left.x, screen_bottom_right.x)),
		floori(minf(screen_top_left.y, screen_bottom_right.y))
	)
	var crop_end := Vector2i(
		ceili(maxf(screen_top_left.x, screen_bottom_right.x)),
		ceili(maxf(screen_top_left.y, screen_bottom_right.y))
	)
	var image_rect := Rect2i(Vector2i.ZERO, image.get_size())
	var crop_rect := Rect2i(crop_start, crop_end - crop_start).intersection(image_rect)
	if crop_rect.size.x <= 0 or crop_rect.size.y <= 0:
		return {}
	var cropped := image.get_region(crop_rect)
	if cropped.get_width() > 960:
		var target_height := maxi(1, roundi(cropped.get_height() * 960.0 / cropped.get_width()))
		cropped.resize(960, target_height, Image.INTERPOLATE_NEAREST)
	var inverse := canvas_transform.affine_inverse()
	var world_top_left := inverse * (Vector2(crop_rect.position) / render_scale) - global_position
	var world_bottom_right := inverse * (Vector2(crop_rect.end) / render_scale) - global_position
	_external_frame_cache = {
		"format": "png_base64",
		"width": cropped.get_width(),
		"height": cropped.get_height(),
		"data": Marshalls.raw_to_base64(cropped.save_png_to_buffer()),
		"world_rect": {
			"x": world_top_left.x,
			"y": world_top_left.y,
			"width": world_bottom_right.x - world_top_left.x,
			"height": world_bottom_right.y - world_top_left.y,
		},
		"coordinate_space": "arena_pixels_y_down",
	}
	_external_frame_cached_at = now
	return _external_frame_cache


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
	elif GameSession.local_rl_training:
		_step_rl()
	elif not _round_finished:
		_step_local(delta)


func _step_rl() -> void:
	if _round_finished or _rl_round_change_pending or _controls_blocked():
		return
	if not _rl_streaming and not rl_step_running():
		return
	var delta := GameSession.rl_physics_delta()
	_rl_simulation_tick += 1
	_step_local(delta)
	for tank in _active_tanks:
		tank.simulate_tick(delta, true)
	for projectile in get_tree().get_nodes_in_group("projectiles"):
		(projectile as Bullet).simulate_tick(delta)
	if rl_step_running():
		_rl_ticks_remaining -= 1
		if _rl_ticks_remaining == 0:
			_rl_step_actions = {}
	if _living_alliances().size() <= 1 or _rl_ammo_exhausted():
		_finish_round()


func _process(_delta: float) -> void:
	if GameSession.is_online() and not multiplayer.is_server():
		_update_remote_presentation()
	elif not _round_countdown.is_stopped():
		hud.set_round_countdown(ceili(_round_countdown.time_left))


func _step_local(delta: float) -> void:
	if _controls_blocked():
		for tank in _active_tanks:
			tank.set_drive(0, 0)
		_clear_automation_controls()
		_pending_fire.clear()
		return
	for team in _active_teams:
		var tank := _team_tanks[team]
		var mode := _controls[team]
		if mode == LocalRoster.ControlMode.RL:
			_apply_rl_control(tank, team, delta)
			continue
		if tank.health == 0:
			continue
		if mode == LocalRoster.ControlMode.AI:
			_bots[team].step(delta, _active_tanks)
		elif mode == LocalRoster.ControlMode.EXTERNAL:
			_apply_external_control(tank, team)
		else:
			var drive := _read_drive(team)
			tank.set_drive(drive.x, drive.y)
		if _pending_fire.has(team):
			_try_fire(tank)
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
				_clear_automation_controls()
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
				elif mode == LocalRoster.ControlMode.EXTERNAL:
					_apply_external_control(tank, team)
				elif team == GameSession.local_slot:
					_set_online_local_drive(tank, team)
				else:
					_remote_drive_timeout[team] = maxf(0.0, _remote_drive_timeout[team] - delta)
					var drive := _remote_drives[team] if _remote_drive_timeout[team] > 0.0 else Vector2.ZERO
					tank.set_drive(drive.x, drive.y)
					if _remote_fire[team] == 1:
						_try_fire(tank)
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


func _apply_external_control(tank: Tank, team: int) -> void:
	if not is_instance_valid(GameSession.external_agent_server) or _controls_blocked():
		if is_instance_valid(GameSession.external_agent_server):
			GameSession.external_agent_server.clear_slot(team)
		tank.set_drive(0, 0)
		return
	var control: Dictionary = GameSession.external_agent_server.get_control(team)
	tank.set_drive(float(control.get("throttle", 0.0)), float(control.get("steering", 0.0)))
	if bool(control.get("fire", false)):
		_try_fire(tank)


func _apply_rl_control(tank: Tank, team: int, delta: float) -> void:
	if rl_step_running():
		if not _rl_step_actions.has(team):
			if tank.health > 0:
				_bots[team].step(delta, _active_tanks)
			return
		var action: Dictionary = _rl_step_actions[team]
		if tank.health > 0:
			tank.set_drive(action["throttle"], action["steering"])
			if _rl_ticks_remaining == GameSession.RL_STEP_TICKS and action["fire"]:
				_try_fire(tank)
		return
	if not is_instance_valid(GameSession.rl_training_server) or _controls_blocked():
		if is_instance_valid(GameSession.rl_training_server):
			GameSession.rl_training_server.clear_slot(team)
		tank.set_drive(0, 0)
		return
	var control: Dictionary = GameSession.rl_training_server.get_control(team)
	if tank.health == 0:
		return
	tank.set_drive(float(control.get("throttle", 0.0)), float(control.get("steering", 0.0)))
	if bool(control.get("fire", false)):
		_try_fire(tank)


func _try_fire(tank: Tank) -> bool:
	if tank.health <= 0 or tank.get_fire_cooldown() > 0.0:
		return false
	if not GameSession.local_rl_training:
		return tank.try_fire()
	var slot := _team_tanks.find(tank)
	if slot < 0 or not _active_teams.has(slot):
		return false
	if _round_ammo[slot] <= 0:
		_blocked_fire_attempts[slot] += 1
		return false
	if not tank.try_fire(true):
		return false
	_round_ammo[slot] -= 1
	return true


func request_tank_fire(tank: Tank) -> bool:
	return _try_fire(tank)


func _rl_ammo_exhausted() -> bool:
	for slot in _active_teams:
		if _team_tanks[slot].health > 0 and _round_ammo[slot] > 0:
			return false
	for projectile: Node in get_tree().get_nodes_in_group("projectiles"):
		if not projectile.is_queued_for_deletion():
			return false
	return true


func _clear_automation_controls() -> void:
	if is_instance_valid(GameSession.external_agent_server):
		for slot in external_agent_slots():
			GameSession.external_agent_server.clear_slot(slot)
	if is_instance_valid(GameSession.rl_training_server):
		for slot in rl_training_slots():
			GameSession.rl_training_server.clear_slot(slot)


func _set_online_local_drive(tank: Tank, team: int) -> void:
	var drive := _read_drive(team)
	tank.set_drive(drive.x, drive.y)
	if _pending_fire.has(team) and not _controls_blocked():
		_try_fire(tank)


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


func record_tank_hit(shooter: Node, target: Object, damage: int, projectile_id: int) -> void:
	var team := _team_tanks.find(shooter)
	var target_team := _team_tanks.find(target)
	var shooter_tank := shooter as Tank
	var target_tank := target as Tank
	var health_before := target_tank.health if target_tank != null else 0
	GameSession.add_match_stat(team, 2, 1.0)
	GameSession.add_match_stat(team, 3, damage)
	_combat_event_id += 1
	_combat_events.append({
		"id": _combat_event_id,
		"projectile_id": projectile_id,
		"round": GameSession.match_round,
		"physics_tick": _rl_simulation_tick if GameSession.local_rl_training else Engine.get_physics_frames(),
		"shooter_slot": team,
		"target_slot": target_team,
		"shooter_alliance": shooter_tank.alliance if shooter_tank != null else -1,
		"target_alliance": target_tank.alliance if target_tank != null else -1,
		"damage": damage,
		"target_health_before": health_before,
		"lethal": target_tank != null and health_before > 0 and damage >= health_before,
	})
	while _combat_events.size() > MAX_COMBAT_EVENTS:
		_combat_events.pop_front()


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
	_clear_automation_controls()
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
	if GameSession.local_rl_training or remaining != 0 or (GameSession.is_online() and not multiplayer.is_server()):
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
	_update_round_display()


func _update_round_display() -> void:
	if not GameSession.local_rl_training:
		hud.set_round(GameSession.match_round, GameSession.match_rounds)


func _finish_round() -> void:
	if _round_finished:
		return
	_round_finished = true
	stop_rl_step()
	_clear_automation_controls()
	if not GameSession.is_online():
		set_physics_process(false)
	for tank in _active_tanks:
		tank.set_physics_process(false)
	if GameSession.local_rl_training:
		for shot in _rl_projectile_states():
			var slot := int(shot["shooter_slot"])
			if slot >= 0:
				_rl_unresolved_shots[slot] += 1
	get_tree().call_group("projectiles", "queue_free")
	var living_alliances := _living_alliances()
	var winner := living_alliances[0] if living_alliances.size() == 1 else -1
	_round_result = "本局平局" if winner < 0 else "%s赢得本局" % LocalRoster.ALLIANCE_NAMES[winner]
	if GameSession.series_active:
		var series_result := _record_series_result(_round_result, winner)
		if not GameSession.local_rl_training:
			_round_result = series_result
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
	if GameSession.local_rl_training:
		return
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
	GameSession.reset_runtime_time_scale()
	if _paused_for_exit:
		get_tree().paused = false
	if is_instance_valid(GameSession.external_agent_server):
		GameSession.external_agent_server.detach_arena(self)
	if is_instance_valid(GameSession.rl_training_server):
		GameSession.rl_training_server.detach_arena(self)
	if GameSession.arena == self:
		GameSession.arena = null
