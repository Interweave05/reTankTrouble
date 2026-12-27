extends RefCounted

const LocalRoster := preload("res://arena/local_roster.gd")
const Tank := preload("res://tank/tank.gd")
const Maze := preload("res://arena/maze.gd")
const Bullet := preload("res://projectile/bullet.gd")
const EXTERNAL_FRAME_CACHE_SECONDS := 0.05

const RoundRules := preload("res://arena/round_rules.gd")


class TrainingState:
	var tick: int
	var controls: PackedInt32Array
	var nicknames: PackedStringArray
	var unresolved_shots: PackedInt32Array
	var controls_blocked: bool
	var countdown: float
	var result: String
	var votes: PackedInt32Array
	var events: Array[Dictionary]


var _rules: RoundRules
var _active_teams: Array[int]
var _arena: Node2D
var _maze: Maze
var _team_tanks: Array[Tank]
var _external_frame_cache: Dictionary = {}
var _external_frame_cached_at := -1.0
var _spawn_states: Array[Dictionary] = []


func _init(arena: Node2D, maze: Maze, tanks: Array[Tank], slots: Array[int], rules: RoundRules) -> void:
	_rules = rules
	_active_teams = slots
	_arena = arena
	_maze = maze
	_team_tanks = tanks


func rl_training_observation(slot: int, include_frame: bool, phase: String, state: TrainingState) -> Dictionary:
	var projectiles: Array[Dictionary] = projectile_states()
	var tanks: Array[Dictionary] = []
	for team in range(_team_tanks.size()):
		tanks.append(_rl_tank_state(team, phase, state))
	var stats: Array[Dictionary] = []
	var stat_names := ["movement_distance", "shots_fired", "hits", "damage_dealt", "wall_bounces"]
	for team in range(_team_tanks.size()):
		var values: Dictionary = {}
		for stat_index in range(stat_names.size()):
			var match_index := team * stat_names.size() + stat_index
			values[stat_names[stat_index]] = (
				float(GameSession.match_stats[match_index])
				if match_index >= 0 and match_index < GameSession.match_stats.size()
				else 0.0
			)
		values["blocked_fire_attempts"] = float(_rules.blocked_fire_attempts[team])
		values["wall_blocked_distance"] = _team_tanks[team].get_wall_blocked_distance()
		values["wall_blocked_seconds"] = _team_tanks[team].get_wall_blocked_seconds()
		values["wall_contacts"] = _team_tanks[team].get_wall_contacts()
		values["unresolved_shots"] = state.unresolved_shots[team]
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
		"physics_tick": state.tick,
		"physics_hz": roundi(1.0 / GameSession.rl_physics_delta()),
		"time_scale": GameSession.local_rl_speed if GameSession.local_rl_training else 1.0,
		"phase": phase,
		"self_slot": slot,
		"match": {
			"mode": "local",
			"series_active": GameSession.series_active,
			"round": GameSession.match_round,
			"rounds": GameSession.match_rules.rounds,
			"training_round": GameSession.rl_training_round if GameSession.local_rl_training else 0,
			"target_rounds": GameSession.rl_target_rounds if GameSession.local_rl_training else 0,
			"map_seed": GameSession.maze_seed,
			"random_maze": GameSession.match_rules.random_maze,
			"open_field": GameSession.match_rules.open_field,
			"map_density": GameSession.match_rules.map_density,
			"health": GameSession.match_rules.health,
			"team_damage": GameSession.match_rules.team_damage,
			"self_damage": GameSession.match_rules.self_damage,
			"projectile_count": projectiles.size(),
			"ammo_per_tank": GameSession.match_rules.ammo,
			"active_slots": _active_teams.duplicate(),
			"living_alliances": _rules.living_alliances(),
			"waiting_for_players": phase == "waiting_for_players",
			"controls_blocked": state.controls_blocked,
			"round_finished": phase == "round_finished",
			"series_finished": GameSession.series_active and GameSession.match_round == GameSession.match_rules.rounds and phase == "round_finished",
			"round_countdown_remaining": maxf(0.0, state.countdown),
			"round_result": state.result,
			"next_round_votes": Array(state.votes),
			"scores": scores,
			"statistics": stats,
			"combat_projectile_ids": true,
			"combat_events": state.events.duplicate(true),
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


func _rl_tank_state(slot: int, phase: String, state: TrainingState) -> Dictionary:
	var tank := _team_tanks[slot]
	var active: bool = _active_teams.has(slot)
	var cooldown := tank.get_fire_cooldown()
	var mode := int(state.controls[slot]) if slot < state.controls.size() else LocalRoster.ControlMode.EMPTY
	var alliance := tank.alliance
	var nickname: String = state.nicknames[slot] if slot < state.nicknames.size() else ""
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
		"automated": LocalRoster.BOT_MODES.has(mode) \
			or mode == LocalRoster.ControlMode.EXTERNAL \
			or mode == LocalRoster.ControlMode.RL,
		"position": [tank.position.x, tank.position.y],
		"rotation": tank.rotation,
		"velocity": [tank.get_actual_velocity().x, tank.get_actual_velocity().y],
		"health": tank.health,
		"max_health": tank.max_health,
		"alive": active and tank.health > 0,
		"visible": tank.visible,
		"physics_enabled": active and tank.health > 0 and phase != "round_finished",
		"collision_enabled": tank.collision_layer != 0,
		"fire_cooldown": cooldown,
		"ammo_remaining": _rules.ammo[slot],
		"can_fire": phase == "running" and _rules.can_fire(slot),
		"drive_command": {"throttle": drive.x, "steering": drive.y},
		"motion": tank.get_agent_motion_profile(),
	}


func projectile_states() -> Array[Dictionary]:
	var projectiles: Array[Dictionary] = []
	for projectile: Node in _arena.get_tree().get_nodes_in_group("projectiles"):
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


func capture_spawn_states() -> void:
	_spawn_states.clear()
	for slot in _active_teams:
		var tank := _team_tanks[slot]
		_spawn_states.append({
			"slot": slot,
			"position": [tank.position.x, tank.position.y],
			"rotation": tank.rotation,
		})


func external_agent_map_snapshot() -> Dictionary:
	var walls: Array[Array] = []
	var maze_origin := _maze.position
	var points := _maze.all_wall_points()
	for index in range(0, points.size() - 1, 2):
		var start := maze_origin + points[index]
		var finish := maze_origin + points[index + 1]
		walls.append([start.x, start.y, finish.x, finish.y])
	var vehicle_profile: Dictionary = {}
	if not _active_teams.is_empty():
		vehicle_profile = _team_tanks[_active_teams[0]].get_agent_motion_profile()
	return {
		"coordinate_space": "arena_pixels_y_down",
		"angle_unit": "radians",
		"origin": [maze_origin.x, maze_origin.y],
		"width": _maze.size.x,
		"height": _maze.size.y,
		"wall_width": _maze.wall_width,
		"walls": walls,
		"vehicle": vehicle_profile,
		"rules": GameSession.match_rules.duplicate(),
		"projectile": {
			"collision_radius": Bullet.RADIUS,
			"speed": Bullet.SPEED,
			"lifetime": GameSession.match_rules.lifetime,
			"max_bounces": GameSession.match_rules.bounces,
			"damage": Bullet.DAMAGE,
		},
	}


func external_agent_observation(slot: int, include_frame: bool, phase: String) -> Dictionary:
	var tank := _team_tanks[slot]
	var drive := tank.get_drive_command()
	var observation := {
		"server_time": Time.get_ticks_msec() / 1000.0,
		"physics_tick": Engine.get_physics_frames(),
		"phase": phase,
		"game": {
			"round": GameSession.match_round,
			"rounds": GameSession.match_rules.rounds,
			"team_damage": GameSession.match_rules.team_damage,
		},
		"self": {
			"slot": slot,
			"team": tank.alliance,
			"position": [tank.position.x, tank.position.y],
			"rotation": tank.rotation,
			"velocity": [tank.get_actual_velocity().x, tank.get_actual_velocity().y],
			"health": tank.health,
			"max_health": tank.max_health,
			"alive": tank.health > 0,
			"fire_cooldown": tank.get_fire_cooldown(),
			"ammo_remaining": _rules.ammo[slot] if GameSession.match_rules.ammo > 0 else -1,
			"can_fire": phase == "running" and _rules.can_fire(slot),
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
	var viewport := _arena.get_viewport()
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
	var world_top_left := inverse * (Vector2(crop_rect.position) / render_scale) - _arena.global_position
	var world_bottom_right := inverse * (Vector2(crop_rect.end) / render_scale) - _arena.global_position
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
