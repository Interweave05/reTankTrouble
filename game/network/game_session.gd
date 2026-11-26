extends Node

signal status_changed(message: String)

const PORT := 27042
const ARENA_PATH := "res://arena/arena.tscn"
const MENU_PATH := "res://menu/main_menu.tscn"

var arena: Node
var guest_id := 0
var epoch := 0
var status := ""
var guest_ready := false
var _peer: ENetMultiplayerPeer
var _connect_timer: Timer


func _ready() -> void:
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_open_arena)
	multiplayer.connection_failed.connect(_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)
	_connect_timer = Timer.new()
	_connect_timer.one_shot = true
	_connect_timer.wait_time = 8.0
	_connect_timer.timeout.connect(_connection_failed)
	add_child(_connect_timer)


func is_online() -> bool:
	return _peer != null


func host() -> void:
	close_room()
	var peer := ENetMultiplayerPeer.new()
	if peer.create_server(PORT, 1) != OK:
		_set_status("无法创建房间，请检查 UDP 端口 %d 是否被占用。" % PORT)
		return
	_peer = peer
	multiplayer.multiplayer_peer = peer
	var addresses := IP.get_local_addresses()
	var ipv4 := []
	for address in addresses:
		if address.is_valid_ip_address() and not address.contains(":") and not address.begins_with("127."):
			ipv4.append(address)
	var host_address := " / ".join(ipv4) if not ipv4.is_empty() else "127.0.0.1"
	_set_status("房间已创建，等待玩家加入。\n主机 IP  %s\nUDP  %d" % [host_address, PORT])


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
	if _peer != null:
		var peer := _peer
		_peer = null
		multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
		peer.close()
	guest_id = 0
	guest_ready = false
	epoch = 0
	_set_status(message)


func return_to_menu(message := "") -> void:
	close_room(message)
	get_tree().change_scene_to_file(MENU_PATH)


func rematch() -> void:
	epoch += 1
	guest_ready = false
	_begin_rematch.rpc_id(guest_id, epoch)
	get_tree().reload_current_scene()


func _on_peer_connected(peer_id: int) -> void:
	if is_online() and multiplayer.is_server():
		guest_id = peer_id
		_open_arena()


func _open_arena() -> void:
	_connect_timer.stop()
	_set_status("")
	get_tree().change_scene_to_file(ARENA_PATH)


func _connection_failed() -> void:
	if is_online():
		close_room("连接失败。请确认双方在同一网络，主机已建房。")


func _on_peer_disconnected(peer_id: int) -> void:
	if peer_id == guest_id:
		return_to_menu.call_deferred("对手已离开房间。")


func _on_server_disconnected() -> void:
	if is_online():
		return_to_menu.call_deferred("主机已断开连接。")


func _set_status(message: String) -> void:
	status = message
	status_changed.emit(message)


@rpc("authority", "call_remote", "reliable")
func _begin_rematch(round_id: int) -> void:
	epoch = round_id
	get_tree().reload_current_scene()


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


func _is_guest(round_id: int) -> bool:
	return multiplayer.is_server() and multiplayer.get_remote_sender_id() == guest_id \
		and round_id == epoch and guest_ready and is_instance_valid(arena)


@rpc("authority", "call_remote", "unreliable_ordered")
func show_snapshot(round_id: int, tanks: PackedFloat32Array, shots: PackedVector2Array) -> void:
	if round_id == epoch and is_instance_valid(arena):
		arena.apply_snapshot(tanks, shots)
