extends Node

signal status_changed(message: String)
signal lobby_changed

const PROTOCOL_VERSION := 4
const PORT := 27042
const MAX_SLOTS := 4
const MAX_REMOTE_PEERS := MAX_SLOTS - 1
const ARENA_PATH := "res://arena/arena.tscn"
const MENU_PATH := "res://menu/main_menu.tscn"
const DEFAULT_MAP_DENSITY := 1
const MatchSettings := preload("res://arena/match_settings.gd")
const MAX_RL_TIME_SCALE := 64.0
const RL_STEP_TICKS := 4
const MAX_RL_PARALLEL_GAMES := 16
const RL_AMMO_PER_TANK := 10
const MAX_RL_TARGET_ROUNDS := 2147483647
const MATCH_STATS_PER_TEAM := 5
const MATCH_STATS_SIZE := MATCH_STATS_PER_TEAM * MAX_SLOTS
const LanDiscovery := preload("res://network/lan_discovery.gd")
const LocalRoster := preload("res://arena/local_roster.gd")
const ExternalAgentServer := preload("res://network/external_agent_server.gd")
const RLTrainingServer := preload("res://network/rl_training_server.gd")

var arena: Node
var epoch := 0
var status := ""
var match_rules := MatchSettings.DEFAULTS.duplicate()
var series_active := false
var match_round := 1
var match_score := Vector4i.ZERO
var match_stats := PackedFloat32Array()
var opponent_reactions := {}
var local_controls := PackedInt32Array(LocalRoster.DEFAULT_CONTROLS)
var local_teams := PackedInt32Array([0, 1, 2, 3])
var local_rules := MatchSettings.DEFAULTS.duplicate()
var local_rl_training := false
var local_rl_speed := 1.0
var rl_health := 3
var rl_random_maze := true
var rl_map_density := DEFAULT_MAP_DENSITY
var rl_team_damage := true
var rl_controls := PackedInt32Array()
var rl_teams := PackedInt32Array([0, 1, 2, 3])
var rl_time_scale := 1.0
var rl_parallel_games := 1
var rl_training_round := 1
var rl_target_rounds := 0
var match_controls := PackedInt32Array(LocalRoster.DEFAULT_CONTROLS)
var match_teams := PackedInt32Array([0, 1, 2, 3])
var match_nicknames := PackedStringArray(["玩家", "", "", ""])
var local_nickname := "玩家"
var local_slot := 0
var maze_seed := 0
var room_discoverable := false
var in_lobby := false
var lobby_owners := PackedInt32Array([0, 0, 0, 0])
var round_votes: Dictionary[int, bool] = {}
var peer_to_slot: Dictionary[int, int] = {}
var slot_to_peer: Dictionary[int, int] = {}
var peer_ready: Dictionary[int, bool] = {}

var _peer: ENetMultiplayerPeer
var _connect_timer: Timer
var discovery_interface := ""
var _room_advertiser := LanDiscovery.new()
var external_agent_server: Node
var rl_training_server: Node
var _base_physics_ticks_per_second := 60
var _base_max_physics_steps_per_frame := 8


func _ready() -> void:
	_base_physics_ticks_per_second = Engine.physics_ticks_per_second
	_base_max_physics_steps_per_frame = Engine.max_physics_steps_per_frame
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.connection_failed.connect(_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)
	_connect_timer = Timer.new()
	_connect_timer.one_shot = true
	_connect_timer.wait_time = 8.0
	_connect_timer.timeout.connect(_connection_failed)
	add_child(_connect_timer)
	add_child(_room_advertiser)
	if not OS.get_cmdline_user_args().has("--rl-training"):
		external_agent_server = ExternalAgentServer.new()
		add_child(external_agent_server)
	rl_controls = PackedInt32Array([
		LocalRoster.ControlMode.RL,
		LocalRoster.ControlMode.AI,
		LocalRoster.ControlMode.AI,
		LocalRoster.ControlMode.AI,
	])
	reset_runtime_time_scale()
	_reset_match_stats()


func is_online() -> bool:
	return _peer != null


func start_local(
	health: int, rounds: int, random_maze: bool,
	map_density: int, team_damage: bool, controls: PackedInt32Array,
	teams: PackedInt32Array, training: bool = false, time_scale: float = 1.0,
	parallel_games: int = 1,
) -> void:
	var rules := {
		"health": health, "rounds": rounds, "random_maze": random_maze,
		"map_density": map_density, "team_damage": team_damage,
	}
	if training and controls.has(LocalRoster.ControlMode.RL):
		rules.ammo = RL_AMMO_PER_TANK
		rules.seconds = 0
	start_configured(rules, controls, teams, training, time_scale, parallel_games)


func start_configured(
	rules: Dictionary, controls: PackedInt32Array, teams: PackedInt32Array,
	training := false, time_scale := 1.0, parallel_games := 1,
) -> void:
	if LocalRoster.team_selection_error(controls, teams) != "":
		return
	close_room()
	local_rl_training = training and controls.has(LocalRoster.ControlMode.RL)
	match_rules = MatchSettings.normalize(rules)
	if local_rl_training:
		# RL 配置独立保存，避免覆盖普通本地游戏的角色与规则草稿。
		local_rl_speed = clampf(time_scale, 1.0, MAX_RL_TIME_SCALE)
		rl_parallel_games = clampi(parallel_games, 1, MAX_RL_PARALLEL_GAMES)
		rl_health = match_rules.health
		rl_random_maze = match_rules.random_maze
		rl_map_density = match_rules.map_density
		rl_team_damage = match_rules.team_damage
		rl_controls = controls.duplicate()
		rl_teams = teams.duplicate()
		rl_time_scale = local_rl_speed
		rl_training_round = 1
		rl_target_rounds = 0
		_ensure_rl_training_server()
	else:
		local_rl_speed = 1.0
		local_controls = controls.duplicate()
		local_teams = teams.duplicate()
		local_rules = match_rules.duplicate()
	_reset_series()
	_open_arena()


func next_round(training_seed: int = -1) -> void:
	if not is_online() or multiplayer.is_server():
		if local_rl_training:
			rl_training_round = mini(rl_training_round + 1, MAX_RL_TARGET_ROUNDS)
		if match_round == match_rules.rounds:
			match_round = 1
			match_score = Vector4i.ZERO
			_reset_match_stats()
		else:
			match_round += 1
		if local_rl_training and training_seed >= 0:
			maze_seed = training_seed
		else:
			maze_seed = _round_seed()
		if local_rl_training and training_seed >= 0:
			match_round = 1
			match_score = Vector4i.ZERO
			_reset_match_stats()
		if is_online():
			epoch += 1
			_reset_round_votes()
			_send_round_to_peers()
		get_tree().reload_current_scene()


func set_rl_training_target(target_rounds: int) -> bool:
	if not local_rl_training or is_online() or target_rounds < 0 or target_rounds > MAX_RL_TARGET_ROUNDS:
		return false
	rl_target_rounds = target_rounds
	return true


func host() -> Error:
	close_room()
	var peer := ENetMultiplayerPeer.new()
	peer.set_bind_ip("*")
	var error := peer.create_server(PORT, MAX_REMOTE_PEERS)
	if error != OK:
		_set_status("无法创建房间，请检查 UDP 端口 %d 是否被占用。" % PORT)
		return error
	match_controls = PackedInt32Array(LocalRoster.DEFAULT_REMOTE_CONTROLS)
	match_teams = LocalRoster.default_teams()
	local_slot = 0
	match_nicknames = PackedStringArray(["", "", "", ""])
	match_nicknames[local_slot] = _normalize_nickname(local_nickname)
	match_rules = MatchSettings.DEFAULTS.duplicate()
	in_lobby = true
	_peer = peer
	multiplayer.multiplayer_peer = peer
	peer_to_slot[1] = local_slot
	slot_to_peer[local_slot] = 1
	peer_ready[1] = true
	_publish_lobby()
	return OK


func _reset_series() -> void:
	series_active = true
	match_round = 1
	match_score = Vector4i.ZERO
	_reset_match_stats()
	maze_seed = _round_seed()


func _round_seed() -> int:
	if not local_rl_training and match_rules.random_maze and match_rules.map_seed > 0:
		return (int(match_rules.map_seed) + match_round - 2) % 2147483647 + 1
	return randi()


func _reset_match_stats() -> void:
	opponent_reactions.clear()
	match_stats.resize(MATCH_STATS_SIZE)
	match_stats.fill(0.0)


func add_match_stat(team: int, stat_index: int, amount: float) -> void:
	var index := team * MATCH_STATS_PER_TEAM + stat_index
	if not series_active or team < 0 or stat_index < 0 or stat_index >= MATCH_STATS_PER_TEAM \
			or index >= match_stats.size():
		return
	match_stats[index] += amount


func join(address: String, nickname: String = "") -> void:
	close_room()
	local_nickname = _normalize_nickname(nickname if not nickname.is_empty() else local_nickname)
	local_slot = -1
	var endpoint := _parse_join_endpoint(address)
	if endpoint.is_empty():
		_set_status("地址格式无效。请输入 IPv4、IPv6 或域名，可附加端口。")
		return
	var peer := ENetMultiplayerPeer.new()
	var target: String = endpoint["host"]
	var port: int = endpoint["port"]
	if peer.create_client(target, port) != OK:
		_set_status("无法发起连接。请确认主机已创建房间，且双方防火墙允许 UDP %d 入站。" % port)
		return
	_peer = peer
	multiplayer.multiplayer_peer = peer
	_connect_timer.start()
	var display_host := "[%s]" % target if target.contains(":") else target
	_set_status("正在连接 %s:%d …" % [display_host, port])


func _parse_join_endpoint(input: String) -> Dictionary:
	var target := input.strip_edges()
	var port := PORT
	if target.is_empty():
		return {}
	if target.begins_with("["):
		var closing_bracket := target.find("]")
		if closing_bracket <= 1:
			return {}
		var ipv6_address := target.substr(1, closing_bracket - 1)
		if not ipv6_address.contains(":") or not ipv6_address.is_valid_ip_address():
			return {}
		var suffix := target.substr(closing_bracket + 1)
		if not suffix.is_empty():
			if not suffix.begins_with(":"):
				return {}
			port = _parse_port(suffix.substr(1))
			if port == 0:
				return {}
		target = ipv6_address
	elif not target.is_valid_ip_address():
		var colon := target.find(":")
		if colon >= 0:
			if colon != target.rfind(":"):
				return {}
			port = _parse_port(target.substr(colon + 1))
			if port == 0:
				return {}
			target = target.substr(0, colon)
	if target.is_empty() or target.contains(" ") or target.contains("/") or target.contains("[") or target.contains("]"):
		return {}
	return {"host": target, "port": port}


func _parse_port(value: String) -> int:
	if not value.is_valid_int():
		return 0
	var port := int(value)
	return port if port >= 1 and port <= 65535 else 0


func close_room(message := "") -> void:
	_connect_timer.stop()
	_room_advertiser.stop()
	if is_instance_valid(external_agent_server) and is_instance_valid(arena):
		external_agent_server.detach_arena(arena)
	if is_instance_valid(rl_training_server) and is_instance_valid(arena):
		rl_training_server.detach_arena(arena)
	if is_instance_valid(rl_training_server):
		rl_training_server.queue_free()
	rl_training_server = null
	if _peer != null:
		var peer := _peer
		_peer = null
		multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
		peer.close()
	epoch = 0
	series_active = false
	local_rl_training = false
	local_rl_speed = 1.0
	rl_training_round = 1
	rl_target_rounds = 0
	reset_runtime_time_scale()
	in_lobby = false
	lobby_owners.fill(0)
	room_discoverable = false
	match_stats = PackedFloat32Array()
	peer_to_slot.clear()
	slot_to_peer.clear()
	peer_ready.clear()
	round_votes.clear()
	local_slot = 0
	_set_status(message)


func return_to_menu(message := "") -> void:
	close_room(message)
	get_tree().change_scene_to_file(MENU_PATH)


func _on_connected_to_server() -> void:
	request_join.rpc_id(1, local_nickname, PROTOCOL_VERSION)
	_set_status("已连接房间，正在分配玩家席位…")


func _on_peer_disconnected(peer_id: int) -> void:
	if not is_online() or not multiplayer.is_server():
		return
	var slot := int(peer_to_slot.get(peer_id, -1))
	if slot < 0:
		return
	_remove_player(peer_id, slot)
	if in_lobby:
		_publish_lobby()
		return
	_publish_takeover("")


func _remove_player(peer_id: int, slot: int) -> void:
	peer_to_slot.erase(peer_id)
	peer_ready.erase(peer_id)
	round_votes.erase(peer_id)
	slot_to_peer.erase(slot)
	if in_lobby:
		match_nicknames[slot] = ""
	else:
		match_nicknames[slot] += "（AI）"
		match_controls[slot] = LocalRoster.ControlMode.AI


func replace_unready_players() -> void:
	if not is_online() or not multiplayer.is_server() or in_lobby:
		return
	var replaced := PackedStringArray()
	for peer_id: int in peer_ready.keys():
		if peer_id == 1 or peer_ready.get(peer_id, true):
			continue
		var slot: int = peer_to_slot[peer_id]
		replaced.append(LocalRoster.TEAM_NAMES[slot])
		_remove_player(peer_id, slot)
		_peer.disconnect_peer(peer_id)
	if not replaced.is_empty():
		_publish_takeover("%s加载超时，已由 AI 接管。" % "、".join(replaced))


func _publish_takeover(message: String) -> void:
	if is_instance_valid(arena):
		arena.refresh_online_configuration(message)
	for remaining_peer: int in peer_ready:
		if remaining_peer != 1 and peer_ready[remaining_peer]:
			_update_match_roster.rpc_id(remaining_peer, epoch, match_controls, match_nicknames, message)
	_broadcast_round_votes()
	_advance_if_confirmed()


func _on_server_disconnected() -> void:
	if is_online():
		if series_active or in_lobby:
			return_to_menu.call_deferred("主机已断开连接。")
		else:
			close_room.call_deferred("主机已断开连接。")


func _connection_failed() -> void:
	if is_online():
		close_room("连接超时。请确认主机防火墙允许 UDP %d 入站。IPv6 还需使用全局地址并允许路由器入站。" % PORT)


func _set_status(message: String) -> void:
	status = message
	status_changed.emit(message)


func _send_round_to_peers() -> void:
	for peer_id in peer_to_slot.keys():
		if int(peer_id) != 1:
			_send_round(int(peer_id))


func _send_round(peer_id: int) -> void:
	if not peer_to_slot.has(peer_id):
		return
	peer_ready[peer_id] = false
	_begin_round.rpc_id(
		peer_id, epoch, match_rules, match_round, match_score, maze_seed,
		match_stats, match_controls, match_teams, match_nicknames, int(peer_to_slot[peer_id])
	)


func _open_arena() -> void:
	_connect_timer.stop()
	_set_status("")
	apply_runtime_time_scale()
	get_tree().change_scene_to_file(ARENA_PATH)


func apply_runtime_time_scale() -> void:
	var accelerated := local_rl_training and not is_online()
	var time_scale := local_rl_speed if accelerated else 1.0
	Engine.time_scale = time_scale
	Engine.physics_ticks_per_second = roundi(_base_physics_ticks_per_second * time_scale)
	Engine.max_physics_steps_per_frame = (
		maxi(_base_max_physics_steps_per_frame, ceili(_base_max_physics_steps_per_frame * time_scale))
		if accelerated else _base_max_physics_steps_per_frame
	)


func rl_physics_delta() -> float:
	return 1.0 / _base_physics_ticks_per_second


func reset_runtime_time_scale() -> void:
	Engine.time_scale = 1.0
	Engine.physics_ticks_per_second = _base_physics_ticks_per_second
	Engine.max_physics_steps_per_frame = _base_max_physics_steps_per_frame


func _ensure_rl_training_server() -> void:
	if is_instance_valid(rl_training_server):
		return
	rl_training_server = RLTrainingServer.new()
	add_child(rl_training_server)


func _find_open_player_slot() -> int:
	for index in range(MAX_SLOTS):
		if LocalRoster.is_human_mode(match_controls[index]) \
				and not slot_to_peer.has(index):
			return index
	return -1


func _publish_lobby() -> void:
	var can_join := _find_open_player_slot() >= 0
	if can_join and not room_discoverable:
		room_discoverable = _room_advertiser.advertise_room(discovery_interface) == OK
	elif not can_join and room_discoverable:
		_room_advertiser.stop()
		room_discoverable = false
	lobby_owners.fill(0)
	for slot: int in slot_to_peer:
		lobby_owners[slot] = slot_to_peer[slot]
	for peer_id: int in peer_to_slot:
		if peer_id != 1:
			_send_lobby(peer_id)
	lobby_changed.emit()


func _send_lobby(peer_id: int) -> void:
	_receive_lobby.rpc_id(
		peer_id, match_controls, match_teams, match_nicknames, lobby_owners,
		match_rules, PROTOCOL_VERSION
	)


func set_lobby_rules(rules: Dictionary) -> void:
	if in_lobby and multiplayer.is_server():
		match_rules = MatchSettings.normalize(rules)
		_publish_lobby()


func set_lobby_role(slot: int, mode: int) -> void:
	if not in_lobby or not multiplayer.is_server() or slot < 0 or slot >= MAX_SLOTS:
		return
	if slot_to_peer.has(slot):
		return
	if mode == LocalRoster.ControlMode.RL:
		return
	if mode != LocalRoster.ControlMode.EMPTY and not LocalRoster.BOT_MODES.has(mode) \
			and mode != LocalRoster.ControlMode.EXTERNAL \
			and not LocalRoster.PLAYER_MODES.has(mode):
		return
	match_controls[slot] = mode
	_publish_lobby()


func set_unoccupied_lobby_team(slot: int, alliance: int) -> void:
	if not in_lobby or not multiplayer.is_server() or slot < 0 or slot >= MAX_SLOTS:
		return
	if not slot_to_peer.has(slot) and alliance >= 0 and alliance < LocalRoster.ALLIANCE_NAMES.size():
		match_teams[slot] = alliance
		_publish_lobby()


func lobby_start_error() -> String:
	return LocalRoster.team_selection_error(lobby_participants(), match_teams, true)


func lobby_participants() -> PackedInt32Array:
	var controls := match_controls.duplicate()
	for slot in range(MAX_SLOTS):
		if LocalRoster.is_human_mode(controls[slot]) and lobby_owners[slot] == 0:
			controls[slot] = LocalRoster.ControlMode.EMPTY
	return controls


func start_online_match() -> void:
	if not in_lobby or not multiplayer.is_server() or not lobby_start_error().is_empty():
		return
	match_controls = lobby_participants()
	for slot in range(MAX_SLOTS):
		if LocalRoster.BOT_MODES.has(match_controls[slot]):
			match_nicknames[slot] = LocalRoster.CONTROL_NAMES[match_controls[slot]]
		elif match_controls[slot] == LocalRoster.ControlMode.EXTERNAL:
			match_nicknames[slot] = "外部 AI"
	in_lobby = false
	local_rl_training = false
	local_rl_speed = 1.0
	reset_runtime_time_scale()
	_reset_series()
	_room_advertiser.stop()
	room_discoverable = false
	epoch += 1
	_reset_round_votes()
	_send_round_to_peers()
	_open_arena()


func choose_lobby_seat(slot: int, alliance: int, mode: int) -> void:
	if not in_lobby:
		return
	if multiplayer.is_server():
		_apply_lobby_choice(1, slot, alliance, mode)
	else:
		_request_lobby_choice.rpc_id(1, slot, alliance, mode)


@rpc("any_peer", "call_remote", "reliable")
func _request_lobby_choice(slot: int, alliance: int, mode: int) -> void:
	if multiplayer.is_server():
		_apply_lobby_choice(multiplayer.get_remote_sender_id(), slot, alliance, mode)


func _apply_lobby_choice(peer_id: int, slot: int, alliance: int, mode: int) -> void:
	if not in_lobby or not peer_to_slot.has(peer_id):
		return
	if slot < 0 or slot >= MAX_SLOTS or alliance < 0 or alliance >= LocalRoster.ALLIANCE_NAMES.size():
		return
	if not LocalRoster.PLAYER_MODES.has(mode) or not LocalRoster.is_human_mode(match_controls[slot]):
		if peer_id != 1:
			_send_lobby(peer_id)
		return
	var old_slot := int(peer_to_slot[peer_id])
	if slot != old_slot:
		if slot_to_peer.has(slot):
			if peer_id != 1:
				_send_lobby(peer_id)
			return
		match_nicknames[slot] = match_nicknames[old_slot]
		match_nicknames[old_slot] = ""
		slot_to_peer.erase(old_slot)
		slot_to_peer[slot] = peer_id
		peer_to_slot[peer_id] = slot
		if peer_id == 1:
			local_slot = slot
	match_teams[slot] = alliance
	match_controls[slot] = mode
	_publish_lobby()


@rpc("authority", "call_remote", "reliable")
func _receive_lobby(
	controls: PackedInt32Array, teams: PackedInt32Array,
	nicknames: PackedStringArray, owners: PackedInt32Array,
	rules: Dictionary, version: int = 0,
) -> void:
	if not is_online() or series_active:
		return
	if version != PROTOCOL_VERSION:
		close_room.call_deferred("联机协议版本不一致，请使用相同版本的游戏。")
		return
	_connect_timer.stop()
	in_lobby = true
	match_controls = controls
	match_teams = teams
	match_nicknames = nicknames
	lobby_owners = owners
	match_rules = MatchSettings.normalize(rules)
	local_slot = owners.find(multiplayer.get_unique_id())
	_set_status("")
	lobby_changed.emit()


@rpc("authority", "call_remote", "reliable")
func _update_match_roster(round_id: int, controls: PackedInt32Array, nicknames: PackedStringArray, message: String) -> void:
	if round_id != epoch:
		return
	match_controls = controls
	match_nicknames = nicknames
	if is_instance_valid(arena):
		arena.refresh_online_configuration(message)


func _normalize_nickname(value: String) -> String:
	var result := value.replace("\n", " ").replace("\r", " ").replace("\t", " ").strip_edges()
	if result.is_empty():
		return "玩家"
	return result.substr(0, 12)


func _reset_round_votes() -> void:
	round_votes.clear()
	for peer_id in peer_to_slot.keys():
		round_votes[int(peer_id)] = false


func set_round_vote(slot: int) -> void:
	if not multiplayer.is_server() or not slot_to_peer.has(slot):
		return
	var peer_id := int(slot_to_peer[slot])
	if bool(round_votes.get(peer_id, true)):
		return
	round_votes[peer_id] = true
	_broadcast_round_votes()
	_advance_if_confirmed()


func _advance_if_confirmed() -> void:
	if not round_votes.is_empty() and not round_votes.values().has(false) and is_instance_valid(arena):
		arena.advance_from_network.call_deferred()


func _broadcast_round_votes() -> void:
	var votes := PackedInt32Array([0, 0, 0, 0])
	for peer_id in round_votes.keys():
		var slot := int(peer_to_slot.get(peer_id, -1))
		if slot >= 0 and bool(round_votes[peer_id]):
			votes[slot] = 1
	if is_instance_valid(arena):
		arena.apply_next_round_votes(votes)
	for peer_id: int in peer_ready:
		if peer_id != 1 and peer_ready[peer_id]:
			show_next_round_votes.rpc_id(peer_id, epoch, votes)


@rpc("any_peer", "call_remote", "reliable")
func request_join(nickname: String, version: int = 0) -> void:
	if not is_online() or not multiplayer.is_server():
		return
	var peer_id := multiplayer.get_remote_sender_id()
	if peer_to_slot.has(peer_id):
		return
	if version != PROTOCOL_VERSION:
		_reject_peer(peer_id, "联机协议版本不一致，请使用相同版本的游戏。")
		return
	var slot := _find_open_player_slot() if in_lobby else -1
	if slot < 0:
		var message := "房间中的玩家席位已满。" if in_lobby else "比赛已开始，请等待房主创建新房间。"
		_reject_peer(peer_id, message)
		return
	peer_to_slot[peer_id] = slot
	slot_to_peer[slot] = peer_id
	peer_ready[peer_id] = false
	match_nicknames[slot] = _normalize_nickname(nickname)
	_publish_lobby()


func _reject_peer(peer_id: int, message: String) -> void:
	# 先让客户端收到原因并自行断开，超时再清理未响应的连接。
	var server := _peer
	reject_join.rpc_id(peer_id, message)
	await get_tree().create_timer(1.0).timeout
	if _peer == server and multiplayer.get_peers().has(peer_id) and not peer_to_slot.has(peer_id):
		server.disconnect_peer(peer_id)


@rpc("authority", "call_remote", "reliable")
func reject_join(message: String) -> void:
	close_room.call_deferred(message)


@rpc("authority", "call_remote", "reliable")
func _begin_round(
	round_id: int, rules: Dictionary,
	current_round: int, score: Vector4i, layout_seed: int,
	stats: PackedFloat32Array,
	controls: PackedInt32Array, teams: PackedInt32Array,
	nicknames: PackedStringArray, assigned_slot: int,
) -> void:
	if not is_online() or multiplayer.is_server():
		return
	in_lobby = false
	local_rl_training = false
	local_rl_speed = 1.0
	reset_runtime_time_scale()
	epoch = round_id
	match_rules = MatchSettings.normalize(rules)
	match_round = clampi(current_round, 1, match_rules.rounds)
	match_score = score
	match_stats = stats
	match_controls = controls
	match_teams = teams
	match_nicknames = nicknames
	local_slot = assigned_slot
	maze_seed = layout_seed
	series_active = true
	_open_arena()


@rpc("any_peer", "call_remote", "reliable")
func ready_for_round(round_id: int, slot: int) -> void:
	if not is_online() or in_lobby or not multiplayer.is_server() or round_id != epoch or slot < 0:
		return
	var peer_id := multiplayer.get_remote_sender_id()
	if int(peer_to_slot.get(peer_id, -1)) == slot and not peer_ready.get(peer_id, false):
		peer_ready[peer_id] = true
		_update_match_roster.rpc_id(peer_id, epoch, match_controls, match_nicknames, "")
		if is_instance_valid(arena):
			arena.sync_round_result(peer_id)


func all_players_ready() -> bool:
	return not peer_ready.values().has(false)


func ready_guests() -> Array[int]:
	var guests: Array[int] = []
	for peer_id: int in peer_ready:
		if peer_id != 1 and peer_ready[peer_id]:
			guests.append(peer_id)
	return guests


@rpc("authority", "call_remote", "reliable")
func show_round_result(round_id: int, result: String, score: Vector4i, stats: PackedFloat32Array, tanks: PackedFloat32Array, ammo: PackedInt32Array) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_round_result(result, score, stats, tanks, ammo)


@rpc("any_peer", "call_remote", "unreliable_ordered")
func drive_player(round_id: int, slot: int, sequence: int, drive: Vector2) -> void:
	if _is_authorized_player(round_id, slot) and drive.is_finite():
		arena.receive_remote_drive(slot, sequence, drive.clamp(-Vector2.ONE, Vector2.ONE))


func flush_gameplay() -> void:
	if _peer != null and _peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED:
		_peer.host.flush()


@rpc("any_peer", "call_remote", "reliable")
func fire_player(round_id: int, slot: int, sequence: int, drive: Vector2) -> void:
	if _is_authorized_player(round_id, slot) and drive.is_finite():
		arena.receive_remote_drive(slot, sequence, drive.clamp(-Vector2.ONE, Vector2.ONE))
		arena.receive_remote_fire(slot, sequence)


@rpc("any_peer", "call_remote", "reliable")
func request_next_round(round_id: int, slot: int) -> void:
	if _is_authorized_player(round_id, slot):
		arena.confirm_next_round(slot)


func _is_authorized_player(round_id: int, slot: int) -> bool:
	if not is_online() or in_lobby or not multiplayer.is_server() or round_id != epoch:
		return false
	var peer_id := multiplayer.get_remote_sender_id()
	return slot >= 0 and int(peer_to_slot.get(peer_id, -1)) == slot \
		and bool(peer_ready.get(peer_id, false)) and is_instance_valid(arena)


@rpc("authority", "call_remote", "reliable")
func show_next_round_votes(round_id: int, votes: PackedInt32Array) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_next_round_votes(votes)


@rpc("authority", "call_remote", "reliable")
func show_shot_sound(round_id: int, slot: int, instant_hit: Vector2) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.play_remote_fire_sound(slot, instant_hit)


@rpc("authority", "call_remote", "unreliable")
func show_snapshot(
	round_id: int, tick: int, acknowledged: int, tanks: PackedFloat32Array, shots: PackedInt32Array, ammo: PackedInt32Array,
) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_snapshot(tick, acknowledged, tanks, shots, ammo)
