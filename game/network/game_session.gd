extends Node

signal status_changed(message: String)

const PORT := 27042
const ARENA_PATH := "res://arena/arena.tscn"
const MENU_PATH := "res://menu/main_menu.tscn"
const DEFAULT_MAP_DENSITY := 1
const MATCH_STATS_PER_TEAM := 5
const MATCH_STATS_SIZE := MATCH_STATS_PER_TEAM * 2
const LanDiscovery := preload("res://network/lan_discovery.gd")
const LocalRoster := preload("res://arena/local_roster.gd")

var arena: Node
var guest_id := 0
var epoch := 0
var status := ""
var guest_ready := false
var match_health := 3
var match_rounds := 3
var match_random_maze := true
var match_map_density := DEFAULT_MAP_DENSITY
var match_self_damage := false
var series_active := false
var match_round := 1
var match_score := Vector4i.ZERO
var match_stats := PackedFloat32Array()
var local_controls := PackedInt32Array(LocalRoster.DEFAULT_CONTROLS)
var maze_seed := 0
var host_address := ""
var room_discoverable := false
var _peer: ENetMultiplayerPeer
var _connect_timer: Timer
var _room_advertiser := LanDiscovery.new()


func _ready() -> void:
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connection_failed.connect(_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)
	_connect_timer = Timer.new()
	_connect_timer.one_shot = true
	_connect_timer.wait_time = 8.0
	_connect_timer.timeout.connect(_connection_failed)
	add_child(_connect_timer)
	add_child(_room_advertiser)


func is_online() -> bool:
	return _peer != null


func start_local(
	health: int, rounds: int, random_maze: bool,
	map_density: int, self_damage: bool, controls: PackedInt32Array,
) -> void:
	if not LocalRoster.selection_error(controls).is_empty():
		return
	close_room()
	local_controls = controls.duplicate()
	_configure_series(health, rounds, random_maze, map_density, self_damage)
	_reset_match_stats(LocalRoster.TEAM_NAMES.size())
	_open_arena()


func next_round() -> void:
	if is_online() and (not multiplayer.is_server() or not guest_ready):
		return
	if match_round == match_rounds:
		match_round = 1
		match_score = Vector4i.ZERO
		_reset_match_stats(2 if is_online() else LocalRoster.TEAM_NAMES.size())
	else:
		match_round += 1
	maze_seed = randi()
	if is_online():
		epoch += 1
		guest_ready = false
		_send_round()
	get_tree().reload_current_scene()


func host(
	health: int, rounds: int, random_maze: bool,
	map_density: int = DEFAULT_MAP_DENSITY, self_damage: bool = false,
) -> Error:
	close_room()
	var peer := ENetMultiplayerPeer.new()
	var error := peer.create_server(PORT, 1)
	if error != OK:
		_set_status("无法创建房间，请检查 UDP 端口 %d 是否被占用。" % PORT)
		return error
	_configure_series(health, rounds, random_maze, map_density, self_damage)
	_peer = peer
	multiplayer.multiplayer_peer = peer
	var addresses := IP.get_local_addresses()
	var ipv4: Array[String] = []
	var link_local: Array[String] = []
	for address in addresses:
		if address.is_valid_ip_address() and not address.contains(":") and not address.begins_with("127."):
			if address.begins_with("169.254."):
				link_local.append(address)
			else:
				ipv4.append(address)
	if ipv4.is_empty():
		ipv4 = link_local
	host_address = " / ".join(ipv4) if not ipv4.is_empty() else "127.0.0.1"
	room_discoverable = _room_advertiser.advertise_room() == OK
	_open_arena()
	return OK


func _configure_series(
	health: int, rounds: int, random_maze: bool, map_density: int, self_damage: bool,
) -> void:
	match_health = clampi(health, 1, 10)
	match_rounds = clampi(rounds, 1, 15)
	match_random_maze = random_maze
	match_map_density = clampi(map_density, 0, 2)
	match_self_damage = self_damage
	series_active = true
	match_round = 1
	match_score = Vector4i.ZERO
	_reset_match_stats()
	maze_seed = randi()


func _reset_match_stats(team_count: int = 2) -> void:
	match_stats.resize(team_count * MATCH_STATS_PER_TEAM)
	match_stats.fill(0.0)


func add_match_stat(team: int, stat_index: int, amount: float) -> void:
	var index := team * MATCH_STATS_PER_TEAM + stat_index
	if not series_active or team < 0 or index >= match_stats.size():
		return
	match_stats[index] += amount


func join(address: String) -> void:
	close_room()
	if not address.is_valid_ip_address():
		_set_status("请输入主机的局域网 IP。")
		return
	var peer := ENetMultiplayerPeer.new()
	if peer.create_client(address, PORT) != OK:
		_set_status("无法发起连接，请检查主机 IP。")
		return
	_peer = peer
	multiplayer.multiplayer_peer = peer
	_connect_timer.start()
	_set_status("正在连接 %s …" % address)


func close_room(message := "") -> void:
	_connect_timer.stop()
	_room_advertiser.stop()
	if _peer != null:
		var peer := _peer
		_peer = null
		multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
		peer.close()
	guest_id = 0
	guest_ready = false
	epoch = 0
	series_active = false
	host_address = ""
	room_discoverable = false
	match_stats = PackedFloat32Array()
	_set_status(message)


func return_to_menu(message := "") -> void:
	close_room(message)
	get_tree().change_scene_to_file(MENU_PATH)


func _on_peer_connected(peer_id: int) -> void:
	if is_online() and multiplayer.is_server():
		_room_advertiser.stop()
		room_discoverable = false
		guest_id = peer_id
		_send_round()


func _send_round() -> void:
	_begin_round.rpc_id(
		guest_id, epoch, match_health, match_rounds, match_random_maze,
		match_round, Vector2i(match_score.x, match_score.y), maze_seed,
		match_map_density, match_self_damage, match_stats,
	)


func _open_arena() -> void:
	_connect_timer.stop()
	_set_status("")
	get_tree().change_scene_to_file(ARENA_PATH)


func _connection_failed() -> void:
	if is_online():
		close_room("连接失败。请确认双方在同一网络，主机已建房。")


func _on_peer_disconnected(peer_id: int) -> void:
	if peer_id == guest_id:
		guest_ready = false
		return_to_menu.call_deferred("对手已离开房间。")


func _on_server_disconnected() -> void:
	if is_online():
		return_to_menu.call_deferred("主机已断开连接。")


func _set_status(message: String) -> void:
	status = message
	status_changed.emit(message)


@rpc("authority", "call_remote", "reliable")
func _begin_round(
	round_id: int, health: int, rounds: int, random_maze: bool,
	current_round: int, score: Vector2i, layout_seed: int, map_density: int, self_damage: bool,
	stats: PackedFloat32Array,
) -> void:
	if not is_online() or multiplayer.is_server():
		return
	epoch = round_id
	match_health = clampi(health, 1, 10)
	match_rounds = clampi(rounds, 1, 15)
	match_random_maze = random_maze
	match_map_density = clampi(map_density, 0, 2)
	match_self_damage = self_damage
	match_round = clampi(current_round, 1, match_rounds)
	match_score = Vector4i(score.x, score.y, 0, 0)
	match_stats = stats.duplicate() if stats.size() == MATCH_STATS_SIZE else PackedFloat32Array()
	if match_stats.is_empty():
		_reset_match_stats()
	maze_seed = layout_seed
	series_active = true
	_open_arena()


@rpc("any_peer", "call_remote", "reliable")
func ready_for_round(round_id: int) -> void:
	if multiplayer.is_server() and multiplayer.get_remote_sender_id() == guest_id and round_id == epoch:
		guest_ready = true


@rpc("any_peer", "call_remote", "unreliable_ordered")
func drive_guest(round_id: int, drive: Vector2i) -> void:
	if _is_guest(round_id):
		arena.receive_guest_drive(drive.clampi(-1, 1))


@rpc("any_peer", "call_remote", "reliable")
func fire_guest(round_id: int) -> void:
	if _is_guest(round_id):
		arena.receive_guest_fire()


@rpc("any_peer", "call_remote", "reliable")
func confirm_guest_next_round(round_id: int) -> void:
	if _is_guest(round_id):
		arena.confirm_next_round(false)


@rpc("authority", "call_remote", "reliable")
func show_next_round_votes(round_id: int, host: bool, guest: bool) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_next_round_votes(host, guest)


func _is_guest(round_id: int) -> bool:
	return multiplayer.is_server() and multiplayer.get_remote_sender_id() == guest_id \
		and round_id == epoch and guest_ready and is_instance_valid(arena)


@rpc("authority", "call_remote", "unreliable_ordered")
func show_snapshot(
	round_id: int, tanks: PackedFloat32Array, shots: PackedVector2Array,
	stats: PackedFloat32Array,
) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_snapshot(tanks, shots, stats)
