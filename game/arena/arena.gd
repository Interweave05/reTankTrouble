extends Node2D

const GuestPresentation := preload("res://network/guest_presentation.gd")
const LOAD_TIMEOUT_MS := 15000
const PREFERRED_SPAWN_GAP := 180.0
const MAX_SLOTS := 4
const MAX_COMBAT_EVENTS := 128
const LocalRoster := preload("res://arena/local_roster.gd")
const ArenaObservations := preload("res://arena/arena_observations.gd")
const RoundRules := preload("res://arena/round_rules.gd")
const TankAI := preload("res://arena/tank_ai.gd")
const NightmareAI := preload("res://arena/nightmare_ai.gd")
const HellAI := preload("res://arena/hell_ai.gd")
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
var _round_tick := 0
var _seconds_left: int = GameSession.match_rules.seconds
var _rl_round_change_pending := false
var _rl_next_seed := -1
var _paused_for_dialog := false
var _waiting_for_players := false
var _load_deadline_ms := 0
var _round_result := ""
var _next_round_votes := PackedInt32Array([0, 0, 0, 0])
var _guest: GuestPresentation
var _remote_drives: Array[Vector2] = [Vector2.ZERO, Vector2.ZERO, Vector2.ZERO, Vector2.ZERO]
var _remote_drive_timeout := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _shot_serial := 0
var _aim_history: Array[Array] = [[], [], [], []]
var _fire_sequences := PackedInt64Array([0, 0, 0, 0])
var _remote_fire := PackedInt32Array([0, 0, 0, 0])
var _remote_sequences := PackedInt64Array([0, 0, 0, 0])
var _controls := PackedInt32Array()
var _alliances := PackedInt32Array()
var _nicknames := PackedStringArray()
var _active_teams: Array[int] = []
var _active_tanks: Array[Tank] = []
var _bots: Dictionary[int, TankAI] = {}
var _team_plans := {}
var _ai_stats: Label
var _ai_cost := PackedInt64Array([0, 0, 0, 0])
var _ai_peak := 0
var _ai_budget := NightmareAI.FrameBudget.new()
var _pending_fire: Dictionary[int, bool] = {}
var _collecting_actions := false
var _muzzle_impacts: Array[Callable] = []
var _routes: AStar2D
var _combat_events: Array[Dictionary] = []
var _combat_event_id := 0
var _observations: ArenaObservations
var _rules: RoundRules
var _rl_unresolved_shots := PackedInt32Array([0, 0, 0, 0])
var _rl_step_actions: Dictionary = {}
var _rl_ticks_remaining := 0
var _rl_streaming := false
var _rl_simulation_tick := 0


func _enter_tree() -> void:
	GameSession.apply_runtime_time_scale()
	_combat_events.clear()
	_combat_event_id = 0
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
		tank.fire_interval = GameSession.match_rules.cooldown
		if GameSession.series_active:
			tank.max_health = GameSession.match_rules.health
		if _controls[team] != LocalRoster.ControlMode.EMPTY:
			_active_teams.append(team)
			_active_tanks.append(tank)
	_rules = RoundRules.new(tanks, _active_teams, _alliances, GameSession.local_rl_training, GameSession.match_rules)
	_rules.ammo_changed.connect(_update_health)
	if GameSession.series_active:
		var maze: Maze = $Maze
		if GameSession.match_rules.open_field:
			maze.wall_points = PackedVector2Array()
		elif GameSession.match_rules.random_maze:
			maze.randomize_layout(GameSession.maze_seed, GameSession.match_rules.map_density,
				not GameSession.local_rl_training, GameSession.match_rules.symmetric)


func _ready() -> void:
	_observations = ArenaObservations.new(self, _maze, _team_tanks, _active_teams, _rules)
	GameSession.arena = self
	if not external_agent_slots().is_empty() and is_instance_valid(GameSession.external_agent_server):
		GameSession.external_agent_server.attach_arena(self)
	if is_instance_valid(GameSession.rl_training_server) and not rl_training_slots().is_empty():
		GameSession.rl_training_server.attach_arena(self)
	set_process(false)
	_round_countdown.timeout.connect(_request_next_round)
	hud.next_round_requested.connect(_request_next_round)
	_exit_confirm.confirmed.connect(GameSession.return_to_menu, CONNECT_DEFERRED)
	_exit_confirm.visibility_changed.connect(_sync_dialog_pause)
	hud.guide.visibility_changed.connect(_sync_dialog_pause)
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
	_observations.capture_spawn_states()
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
		var mode := _controls[team]
		if _bots.has(team):
			continue
		if mode == LocalRoster.ControlMode.AI_HELL:
			_bots[team] = HellAI.new(_team_tanks[team], _maze, _routes, mode, _team_plans, _rules, _ai_budget)
		elif mode == LocalRoster.ControlMode.AI_NIGHTMARE:
			_bots[team] = NightmareAI.new(_team_tanks[team], _maze, _routes, mode, _team_plans, _rules, _ai_budget)
		elif LocalRoster.BOT_MODES.has(mode) or mode == LocalRoster.ControlMode.RL:
			_bots[team] = TankAI.new(_team_tanks[team], _maze, _routes, mode, _rules)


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


func request_rl_next_round(slot: int, restart: bool, training_seed: int = -1) -> bool:
	if GameSession.is_online() or not rl_training_slots().has(slot):
		return false
	if (not restart and not _round_finished) or _controls_blocked() or _rl_round_change_pending:
		return false
	_rl_round_change_pending = true
	_rl_next_seed = training_seed
	_advance_round.call_deferred()
	return true


func rl_training_observation(slot: int, include_frame: bool) -> Dictionary:
	if not rl_training_slots().has(slot):
		return {}
	var state := ArenaObservations.TrainingState.new()
	state.tick = _rl_simulation_tick
	state.controls = _controls
	state.nicknames = _nicknames
	state.unresolved_shots = _rl_unresolved_shots
	state.controls_blocked = _controls_blocked()
	state.countdown = _round_countdown.time_left
	state.result = _round_result
	state.votes = _next_round_votes
	state.events = _combat_events
	return _observations.rl_training_observation(slot, include_frame, _phase(state.controls_blocked), state)


func external_agent_map_snapshot() -> Dictionary:
	return _observations.external_agent_map_snapshot()


func external_agent_observation(slot: int, include_frame: bool) -> Dictionary:
	if not external_agent_slots().has(slot):
		return {}
	var paused := not GameSession.is_online() and _controls_blocked()
	return _observations.external_agent_observation(slot, include_frame, _phase(paused))


func _phase(paused: bool) -> String:
	if _round_finished:
		return "round_finished"
	if _waiting_for_players:
		return "waiting_for_players"
	return "paused" if paused else "running"


func refresh_online_configuration(message: String) -> void:
	if not GameSession.is_online():
		return
	_controls = GameSession.match_controls.duplicate()
	_nicknames = GameSession.match_nicknames.duplicate()
	if multiplayer.is_server():
		_create_bots()
	hud.set_roster(_active_teams, _controls, _alliances, _nicknames)
	_update_health()
	if not message.is_empty():
		hud.set_status(message)
	if _round_finished:
		_show_result()


func _randomize_spawns(routes: AStar2D) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = GameSession.maze_seed ^ 0x53504157 if GameSession.series_active else randi()
	if not GameSession.series_active or not GameSession.match_rules.random_maze:
		_place_classic_spawns(routes, rng)
		return
	var point_ids := routes.get_point_ids()
	point_ids.sort()
	var available: Array[int] = []
	for id in point_ids:
		if not routes.get_point_connections(id).is_empty():
			available.append(id)
	if available.size() < _active_tanks.size():
		return
	if not GameSession.local_rl_training:
		var spawns := _choose_random_spawns(routes, available, rng)
		for i in range(spawns.size()):
			_place_random_tank(_active_tanks[i], routes, spawns[i], rng)
			if GameSession.match_rules.symmetric:
				var opposite := _mirror_cell(spawns[i])
				var partner := spawns.find(opposite)
				if partner >= 0 and partner < i:
					_active_tanks[i].global_rotation = PI - _active_tanks[partner].global_rotation
		return

	# 保留训练种子对应的原始抽样顺序。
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
		_place_random_tank(tank, routes, id, rng)
		placed.append(tank.global_position)


func _place_random_tank(tank: Tank, routes: AStar2D, id: int, rng: RandomNumberGenerator) -> void:
	tank.global_position = routes.get_point_position(id)
	var exits := routes.get_point_connections(id)
	exits.sort()
	var exit_id := exits[rng.randi_range(0, exits.size() - 1)]
	tank.global_rotation = tank.global_position.angle_to_point(routes.get_point_position(exit_id))


func _mirror_cell(id: int) -> int:
	return id + Maze.GRID_SIZE.x - 1 - 2 * (id % Maze.GRID_SIZE.x)


func _choose_random_spawns(routes: AStar2D, available: Array[int], rng: RandomNumberGenerator) -> Array[int]:
	var pool := available.filter(func(id: int) -> bool: return routes.get_point_connections(id).size() >= 2)
	if pool.size() < _active_tanks.size():
		pool = available.duplicate()
	var mirrored: bool = GameSession.match_rules.symmetric and _active_tanks.size() % 2 == 0
	var order: Array[int] = []
	if mirrored:
		# 同队优先占据同侧，另一侧使用完全镜像的格子。
		var squads := {}
		for i in range(_active_tanks.size()):
			var team := _active_tanks[i].alliance
			if not squads.has(team):
				squads[team] = []
			squads[team].append(i)
		var groups := squads.values()
		groups.sort_custom(func(a: Array, b: Array) -> bool: return a.size() > b.size())
		for group in groups:
			order.append_array(group)
		if rng.randi() % 2 == 1:
			order.reverse()
		pool = pool.filter(func(id: int) -> bool: return id % Maze.GRID_SIZE.x < (Maze.GRID_SIZE.x >> 1))
	var center := routes.get_closest_point(_maze.to_global(_maze.size * 0.5))
	var center_cost := {}
	var pair_cost := {}
	var best: Array[int] = []
	var best_score := -INF
	var diagonal := _maze.size.length()
	# 成组比较，避免前几辆车占完好位置后，最后一辆被迫贴脸出生。
	for attempt in range(1024):
		if attempt >= 64 and best_score >= PREFERRED_SPAWN_GAP:
			break
		var ids: Array[int] = []
		ids.resize(_active_tanks.size())
		var picks := ids.size() >> 1 if mirrored else ids.size()
		for i in range(picks):
			var pick := rng.randi_range(i, pool.size() - 1)
			var id: int = pool[pick]
			pool[pick] = pool[i]
			pool[i] = id
			if mirrored:
				ids[order[i]] = id
				ids[order[i + picks]] = _mirror_cell(id)
			else:
				ids[i] = id
		if attempt == 0 and _maze.safe_starts.size() == 4:
			for i in range(ids.size()):
				if mirrored:
					ids[order[i]] = _maze.safe_starts[(i % picks) * 2 + i / picks]
				else:
					ids[i] = _maze.safe_starts[i]
		var gap := diagonal
		var exposed := 0
		var closest := PackedInt32Array([1000, 1000, 1000, 1000])
		var min_center := 1000
		var max_center := 0
		var ally_spread := 0.0
		var min_exits := 4
		var max_exits := 0
		for i in range(ids.size()):
			if not center_cost.has(ids[i]):
				center_cost[ids[i]] = routes.get_id_path(ids[i], center).size()
			min_center = mini(min_center, center_cost[ids[i]])
			max_center = maxi(max_center, center_cost[ids[i]])
			var exits := routes.get_point_connections(ids[i]).size()
			min_exits = mini(min_exits, exits)
			max_exits = maxi(max_exits, exits)
			var point := _maze.to_local(routes.get_point_position(ids[i]))
			for j in range(i):
				var other := _maze.to_local(routes.get_point_position(ids[j]))
				if _active_tanks[i].alliance == _active_tanks[j].alliance:
					ally_spread = maxf(ally_spread, point.distance_to(other))
					continue
				gap = minf(gap, point.distance_to(other))
				var key := Vector2i(mini(ids[i], ids[j]), maxi(ids[i], ids[j]))
				if not pair_cost.has(key):
					pair_cost[key] = routes.get_id_path(key.x, key.y).size()
				closest[i] = mini(closest[i], pair_cost[key])
				closest[j] = mini(closest[j], pair_cost[key])
				if not _maze.separated(point, other):
					exposed += 1
		if exposed > 0 and not _maze.safe_starts.is_empty():
			continue
		closest.resize(ids.size())
		var distances := Array(closest)
		var score := gap - exposed * diagonal - ally_spread * 0.35 - (max_exits - min_exits) * 45.0
		score -= (max_center - min_center) * 30.0
		score -= (int(distances.max()) - int(distances.min())) * 60.0
		if gap < PREFERRED_SPAWN_GAP:
			score -= (MAX_SLOTS * (MAX_SLOTS - 1) * 0.5 + 1.0) * diagonal
		if score > best_score:
			best = ids
			best_score = score
	return best


func _place_classic_spawns(routes: AStar2D, rng: RandomNumberGenerator) -> void:
	# 随机分配席位后把同队的两辆车排在同侧，保证联机双方按种子复现。
	var remaining := _active_tanks.duplicate()
	var groups := {}
	while not remaining.is_empty():
		var tank: Tank = remaining.pop_at(rng.randi_range(0, remaining.size() - 1))
		if not groups.has(tank.alliance):
			groups[tank.alliance] = []
		groups[tank.alliance].append(tank)
	var squads := groups.values()
	squads.sort_custom(func(a: Array, b: Array) -> bool: return a.size() > b.size())

	# 两位分别表示左右和上下，异或随机角相当于对整组出生点做镜像。
	var corners := [0, 3] if _active_tanks.size() == 2 else [0, 1, 3, 2]
	var mirror := rng.randi_range(0, 3)
	var index := 0
	for squad: Array in squads:
		for tank: Tank in squad:
			var corner := int(corners[index]) ^ mirror
			var x := 1 if corner < 2 else Maze.GRID_SIZE.x - 2
			var y := 1 if corner % 2 == 0 else Maze.GRID_SIZE.y - 2
			tank.global_position = routes.get_point_position(y * Maze.GRID_SIZE.x + x)
			tank.global_rotation = 0.0 if corner < 2 else PI
			index += 1


func _setup_online() -> void:
	if multiplayer.is_server():
		_waiting_for_players = not GameSession.all_players_ready()
		if _waiting_for_players:
			_load_deadline_ms = Time.get_ticks_msec() + LOAD_TIMEOUT_MS
			hud.set_status("正在等待玩家加载地图…")
		return
	for tank in _active_tanks:
		tank.set_physics_process(false)
	_guest = GuestPresentation.new(_team_tanks, _active_teams)
	add_child(_guest)
	GameSession.ready_for_round.rpc_id(1, GameSession.epoch, GameSession.local_slot)


func _run_bot(team: int, delta: float) -> void:
	var start := Time.get_ticks_usec()
	_bots[team].step(delta, _active_tanks)
	_ai_cost[team] = Time.get_ticks_usec() - start


func _update_ai_stats() -> void:
	var total := 0
	for cost in _ai_cost:
		total += cost
	_ai_peak = maxi(_ai_peak, total)
	if Engine.get_physics_frames() % 15 == 0:
		_ai_stats.text = "AI 微秒  绿 %d  红 %d  黄 %d  蓝 %d   总计 %d  峰值 %d   FPS %d" % [
			_ai_cost[0], _ai_cost[1], _ai_cost[2], _ai_cost[3], total, _ai_peak, Engine.get_frames_per_second()]
		_ai_peak = 0


func _physics_process(delta: float) -> void:
	_ai_cost.fill(0)
	if GameSession.local_rl_training:
		_step_rl()
	else:
		_step_controls(delta)
	if _ai_stats != null and _ai_stats.visible:
		_update_ai_stats()
	if not GameSession.local_rl_training and not _round_finished and not _waiting_for_players and _guest == null:
		_set_round_tick(_round_tick + 1)
		var timed_out: bool = _seconds_left == 0 and GameSession.match_rules.seconds > 0
		var exhausted: bool = GameSession.match_rules.ammo > 0 and _rules.round_over(get_tree())
		if timed_out or exhausted:
			# 等本物理帧的弹丸命中处理完，再按存活队伍结算。
			_finish_round.call_deferred()


func _set_round_tick(tick: int) -> void:
	if tick <= _round_tick:
		return
	_round_tick = tick
	var elapsed := floori(float(tick) / Engine.physics_ticks_per_second)
	var remaining := maxi(0, GameSession.match_rules.seconds - elapsed)
	var protection := maxi(0, GameSession.match_rules.protection - elapsed)
	if _seconds_left != remaining or _rules.protection_left != protection:
		_seconds_left = remaining
		_rules.protection_left = protection
		_update_round_display()


func _step_controls(delta: float) -> void:
	# 炮口内的命中也要等所有席位提交本帧动作，避免先遍历的车抢先击毁对手。
	_collecting_actions = true
	if GameSession.is_online():
		_step_online(delta)
	elif not _round_finished:
		_step_local(delta)
	_collecting_actions = false
	for impact in _muzzle_impacts:
		impact.call()
	_muzzle_impacts.clear()


func _step_rl() -> void:
	if _round_finished or _rl_round_change_pending or _controls_blocked():
		return
	if not _rl_streaming and not rl_step_running():
		return
	var delta := GameSession.rl_physics_delta()
	_rl_simulation_tick += 1
	_step_controls(delta)
	for tank in _active_tanks:
		tank.simulate_tick(delta, true)
	for projectile in get_tree().get_nodes_in_group("projectiles"):
		(projectile as Bullet).simulate_tick(delta)
	if rl_step_running():
		_rl_ticks_remaining -= 1
		if _rl_ticks_remaining == 0:
			_rl_step_actions = {}
	if _rules.round_over(get_tree()):
		_finish_round()


func _process(_delta: float) -> void:
	if not _round_countdown.is_stopped():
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
		if LocalRoster.BOT_MODES.has(mode):
			_run_bot(team, delta)
		elif mode == LocalRoster.ControlMode.EXTERNAL:
			_apply_external_control(tank, team)
		else:
			var drive := _read_drive(team)
			tank.set_drive(drive.x, drive.y)
		if _pending_fire.has(team):
			_rules.try_fire(tank)
	_pending_fire.clear()


func _unhandled_input(event: InputEvent) -> void:
	if _round_finished or hud.guide_is_open() or _controls_blocked():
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
			if not GameSession.all_players_ready() and Time.get_ticks_msec() < _load_deadline_ms:
				_clear_automation_controls()
				_pending_fire.clear()
				return
			_waiting_for_players = false
			hud.set_status("")
			if not GameSession.all_players_ready():
				GameSession.replace_unready_players()
		if not _round_finished:
			for team in _active_teams:
				var tank := _team_tanks[team]
				if tank.health == 0:
					continue
				var mode := _controls[team]
				if LocalRoster.BOT_MODES.has(mode) and _bots.has(team):
					_run_bot(team, delta)
				elif mode == LocalRoster.ControlMode.EXTERNAL:
					_apply_external_control(tank, team)
				elif team == GameSession.local_slot:
					_set_online_local_drive(tank, team)
				else:
					_remote_drive_timeout[team] = maxf(0.0, _remote_drive_timeout[team] - delta)
					var drive := _remote_drives[team] if _remote_drive_timeout[team] > 0.0 else Vector2.ZERO
					tank.set_drive(drive.x, drive.y)
					var history := _aim_history[team]
					history.append([_remote_sequences[team], tank.global_rotation])
					if history.size() > ceili(Engine.physics_ticks_per_second * 0.15):
						history.pop_front()
					if _remote_fire[team] == 1:
						_rules.try_fire(tank, _shot_angle(team))
						_remote_fire[team] = 0
			# 子节点的坦克和弹丸完成本帧运动后，再确认本帧输入。
			_publish_snapshot.call_deferred()
	elif not _round_finished and _guest != null and _guest.has_snapshot():
		var slot := GameSession.local_slot
		_guest.step(delta, _read_drive, _pending_fire.has(slot), _rules.can_fire(slot))
	_pending_fire.clear()


func _apply_external_control(tank: Tank, team: int) -> void:
	if not is_instance_valid(GameSession.external_agent_server):
		tank.set_drive(0, 0)
		return
	var control: Dictionary = GameSession.external_agent_server.get_control(team)
	tank.set_drive(float(control.get("throttle", 0.0)), float(control.get("steering", 0.0)))
	if bool(control.get("fire", false)):
		_rules.try_fire(tank)


func _apply_rl_control(tank: Tank, team: int, delta: float) -> void:
	if rl_step_running():
		if not _rl_step_actions.has(team):
			if tank.health > 0:
				_run_bot(team, delta)
			return
		var action: Dictionary = _rl_step_actions[team]
		if tank.health > 0:
			tank.set_drive(action["throttle"], action["steering"])
			if _rl_ticks_remaining == GameSession.RL_STEP_TICKS and action["fire"]:
				_rules.try_fire(tank)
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
		_rules.try_fire(tank)


func request_tank_fire(tank: Tank) -> bool:
	return _rules.try_fire(tank)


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
		_rules.try_fire(tank)


func _read_drive(team: int) -> Vector2:
	if hud.guide_is_open() or _controls_blocked() or team < 0 or team >= _controls.size():
		return Vector2.ZERO
	var mode := _controls[team]
	if mode == LocalRoster.ControlMode.MOUSE:
		var tank := _team_tanks[team]
		var aim := get_global_mouse_position() - tank.global_position
		var turn := wrapf(aim.angle() - tank.global_rotation, -PI, PI)
		var following := Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) \
				and aim.length_squared() > 400.0
		var reversing := following and Input.is_physical_key_pressed(KEY_SHIFT)
		var throttle := (-1.0 if reversing else 1.0) if following else 0.0
		var steering := clampf(turn * 4.0, -1.0, 1.0) if following else 0.0
		return Vector2(throttle, steering)
	if not LocalRoster.KEY_BINDINGS.has(mode):
		return Vector2.ZERO
	var keys: Array = LocalRoster.KEY_BINDINGS[mode]
	return Vector2(_axis(keys[1], keys[0]), _axis(keys[2], keys[3]))


func receive_remote_drive(slot: int, sequence: int, drive: Vector2) -> void:
	if _round_finished or slot < 0 or slot >= MAX_SLOTS:
		return
	if sequence <= _remote_sequences[slot]:
		return
	_remote_sequences[slot] = sequence
	_remote_drives[slot] = drive
	_remote_drive_timeout[slot] = GuestPresentation.DRIVE_TIMEOUT


# 可靠消息晚到时用首个覆盖该序号的主机帧，位置和碰撞始终按当前帧处理。
func _shot_angle(slot: int) -> float:
	var sequence := _fire_sequences[slot]
	var history := _aim_history[slot]
	if sequence == _remote_sequences[slot] or sequence < history[0][0]:
		return _team_tanks[slot].global_rotation
	for entry: Array in history:
		if entry[0] >= sequence:
			return entry[1]
	return _team_tanks[slot].global_rotation


func receive_remote_fire(slot: int, sequence: int) -> void:
	if _round_finished or not GameSession.all_players_ready() or slot < 0 or slot >= MAX_SLOTS:
		return
	# 可靠开火包可能晚于后续移动包抵达，过期输入不能回放。
	if sequence > _fire_sequences[slot] and _remote_sequences[slot] - sequence <= ceili(GuestPresentation.DRIVE_TIMEOUT * Engine.physics_ticks_per_second):
		_fire_sequences[slot] = sequence
		_remote_fire[slot] = 1


func record_tank_distance(tank: Node, distance: float) -> void:
	GameSession.add_match_stat(_team_tanks.find(tank), 0, distance)


func record_tank_shot(tank: Node, bullet: Bullet) -> void:
	var team := _team_tanks.find(tank)
	GameSession.add_match_stat(team, 1, 1.0)
	_combat_audio.play_fire(tank.global_position, team)
	if GameSession.is_online() and multiplayer.is_server():
		_shot_serial += 1
		bullet.network_id = _shot_serial
		bullet.shooter_slot = team
		_publish_fire.call_deferred(team, bullet)


func _publish_fire(team: int, bullet: Bullet) -> void:
	if not is_inside_tree() or not GameSession.is_online() or not is_instance_valid(bullet):
		return
	# 同一物理帧内发射并命中的弹丸不会进入存活弹丸快照。
	var instant_hit := bullet.position if bullet.is_queued_for_deletion() else Vector2.INF
	for peer_id in GameSession.ready_guests():
		GameSession.show_shot_sound.rpc_id(peer_id, GameSession.epoch, team, instant_hit)


func play_remote_fire_sound(team: int, instant_hit: Vector2) -> void:
	if team < 0 or team >= MAX_SLOTS:
		return
	_combat_audio.play_fire(_team_tanks[team].global_position, team)
	if _guest != null and instant_hit.is_finite():
		_guest.show_instant_hit(instant_hit)


func apply_tank_hit(shooter: Node, target: Tank, damage: int, projectile_id: int) -> void:
	if _collecting_actions:
		_muzzle_impacts.append(apply_tank_hit.bind(shooter, target, damage, projectile_id))
		return
	record_tank_hit(shooter, target, damage, projectile_id)
	target.take_damage(damage)


func record_tank_hit(shooter: Node, target: Object, damage: int, projectile_id: int) -> void:
	var team := _team_tanks.find(shooter)
	var target_team := _team_tanks.find(target)
	var shooter_tank := shooter as Tank
	var target_tank := target as Tank
	var health_before := target_tank.health if target_tank != null else 0
	damage = clampi(damage, 0, health_before)
	if damage == 0 or shooter_tank == null:
		return
	# 结算只统计敌方，训练事件仍需区分自伤、友伤和敌伤。
	if shooter_tank.alliance != target_tank.alliance:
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
		"shooter_alliance": shooter_tank.alliance,
		"target_alliance": target_tank.alliance,
		"damage": damage,
		"target_health_before": health_before,
		"lethal": damage >= health_before,
	})
	while _combat_events.size() > MAX_COMBAT_EVENTS:
		_combat_events.pop_front()


func record_wall_bounce(shooter: Node) -> void:
	GameSession.add_match_stat(_team_tanks.find(shooter), 4, 1.0)


func can_damage(shooter: Object, target: Object) -> bool:
	return _rules.can_damage(shooter, target)


func _tank_snapshot() -> PackedFloat32Array:
	var tanks := PackedFloat32Array()
	for tank in _team_tanks:
		tanks.append(tank.position.x)
		tanks.append(tank.position.y)
		tanks.append(tank.rotation)
		tanks.append(tank.health)
	return tanks


func _publish_snapshot() -> void:
	if _round_finished or not is_inside_tree() or not GameSession.is_online() or not multiplayer.is_server():
		return
	var guests := GameSession.ready_guests()
	if guests.is_empty():
		return
	var tanks := _tank_snapshot()
	# 每弹两整数：编号及低位的席位/反弹数，随后是 1/16 像素坐标和折点。
	var shots := PackedInt32Array()
	for projectile: Bullet in get_tree().get_nodes_in_group("projectiles"):
		if projectile.is_queued_for_deletion():
			continue
		shots.append((projectile.network_id << 5) | (projectile.shooter_slot << 3) | projectile.bounce_points.size())
		shots.append(GuestPresentation.pack_point(projectile.position))
		for point in projectile.bounce_points:
			shots.append(GuestPresentation.pack_point(point))
	var ammo := _rules.ammo if GameSession.match_rules.ammo > 0 else PackedInt32Array()
	for peer_id in guests:
		var slot := GameSession.peer_to_slot[peer_id]
		GameSession.show_snapshot.rpc_id(peer_id, GameSession.epoch, _round_tick, _remote_sequences[slot], tanks, shots, ammo)
	GameSession.flush_gameplay()


func apply_snapshot(tick: int, acknowledged: int, tanks: PackedFloat32Array, shots: PackedInt32Array, ammo: PackedInt32Array) -> void:
	if _guest != null and not _round_finished and tick > _round_tick:
		if ammo.size() == MAX_SLOTS and ammo != _rules.ammo:
			_rules.ammo = ammo
			_update_health()
		_guest.apply_snapshot(tick, acknowledged, tanks, shots)
		_set_round_tick(tick)


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo or _exit_confirm.visible:
		return
	if event.physical_keycode == KEY_F3:
		if _guest != null:
			_guest.toggle_stats(hud)
		elif _ai_stats == null:
			_ai_stats = Label.new()
			_ai_stats.position = Vector2(30, 10)
			_ai_stats.add_theme_color_override("font_color", Color("#283527"))
			hud.add_child(_ai_stats)
		else:
			_ai_stats.visible = not _ai_stats.visible
		return
	if _round_finished and event.physical_keycode == KEY_R:
		_request_next_round()
	elif event.physical_keycode == KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		_show_exit_confirm()


func _controls_blocked() -> bool:
	return _exit_confirm.visible or (hud.guide_is_open() and not GameSession.local_rl_training)


func _show_exit_confirm() -> void:
	_pending_fire.clear()
	if not GameSession.is_online():
		_exit_confirm.dialog_text = "退出后将返回主菜单，当前对局进度会丢失。"
	elif multiplayer.is_server():
		_exit_confirm.dialog_text = "退出后房间将关闭，其他玩家会断开连接。"
	else:
		_exit_confirm.dialog_text = "确定退出当前联机对局并返回主菜单？"
	_exit_confirm.popup_centered()
	_exit_confirm.get_cancel_button().grab_focus()


func _sync_dialog_pause() -> void:
	if GameSession.is_online() or not is_inside_tree():
		return
	if _controls_blocked() and not _paused_for_dialog:
		_pending_fire.clear()
		_clear_automation_controls()
		_paused_for_dialog = true
		get_tree().paused = true
	elif _paused_for_dialog and not _controls_blocked():
		_paused_for_dialog = false
		get_tree().paused = false


func _on_tank_destroyed(tank: Tank) -> void:
	_combat_audio.play_explosion(tank.global_position)


func _on_health_changed(remaining: int) -> void:
	_update_health()
	if GameSession.local_rl_training or remaining != 0 or (GameSession.is_online() and not multiplayer.is_server()):
		return
	if _rules.round_over(get_tree()):
		_finish_round.call_deferred()


func _update_health() -> void:
	for team in _active_teams:
		var alliance := _alliances[team]
		hud.set_team_status(team, _team_tanks[team].health, _team_tanks[team].max_health, GameSession.match_score[alliance], _rules.ammo[team])
	_update_round_display()


func _update_round_display() -> void:
	if not GameSession.local_rl_training:
		var show_time: bool = not _round_finished and GameSession.match_rules.seconds > 0
		hud.set_round(GameSession.match_round, GameSession.match_rules.rounds,
			_seconds_left if show_time else -1, _rules.protection_left)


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
		for shot in _observations.projectile_states():
			var slot := int(shot["shooter_slot"])
			if slot >= 0:
				_rl_unresolved_shots[slot] += 1
	get_tree().call_group("projectiles", "queue_free")
	_round_result = _rules.settle_round(GameSession.match_rules.seconds > 0 and _seconds_left == 0)
	if GameSession.series_active:
		_update_health()
	_show_result()
	if GameSession.is_online():
		for peer_id in GameSession.ready_guests():
			sync_round_result(peer_id)
	elif not GameSession.local_rl_training and GameSession.match_round < GameSession.match_rules.rounds:
		_round_countdown.start()
		hud.set_round_countdown(ceili(_round_countdown.time_left))
		set_process(true)


func sync_round_result(peer_id: int) -> void:
	if _round_finished:
		GameSession.show_round_result.rpc_id(
			peer_id, GameSession.epoch, _round_result, GameSession.match_score, GameSession.match_stats, _tank_snapshot(), _rules.ammo
		)


func apply_round_result(result: String, score: Vector4i, stats: PackedFloat32Array, tanks: PackedFloat32Array, ammo: PackedInt32Array) -> void:
	if _guest == null or _round_finished or tanks.size() != MAX_SLOTS * 4:
		return
	_round_finished = true
	_round_result = result
	GameSession.match_score = score
	GameSession.match_stats = stats
	_rules.ammo = ammo
	_rules.protection_left = 0
	_guest.finish(tanks)
	_update_health()
	_show_result()


func _show_result() -> void:
	if GameSession.local_rl_training:
		return
	var series_finished: bool = GameSession.series_active and GameSession.match_round == GameSession.match_rules.rounds
	hud.show_round_result(_round_result, GameSession.is_online(), series_finished, GameSession.match_score, GameSession.match_stats)
	if GameSession.is_online():
		hud.set_next_round_votes(_next_round_votes, GameSession.local_slot)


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
		GameSession.next_round(_rl_next_seed)
	elif not GameSession.is_online():
		get_tree().reload_current_scene()


func _axis(negative: int, positive: int) -> float:
	return float(Input.is_physical_key_pressed(positive)) - float(Input.is_physical_key_pressed(negative))


func _exit_tree() -> void:
	GameSession.reset_runtime_time_scale()
	if _paused_for_dialog:
		get_tree().paused = false
	if is_instance_valid(GameSession.external_agent_server):
		GameSession.external_agent_server.detach_arena(self)
	if is_instance_valid(GameSession.rl_training_server):
		GameSession.rl_training_server.detach_arena(self)
	if GameSession.arena == self:
		GameSession.arena = null
