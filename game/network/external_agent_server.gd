extends Node

const PROTOCOL_VERSION := 1
const DEFAULT_PORT := 27044
const DEFAULT_BIND_ADDRESS := "127.0.0.1"
const MAX_CONNECTIONS := 4
const MAX_MESSAGE_BYTES := 16 * 1024
const MAX_INBOUND_PACKETS_PER_POLL := 32
const OBSERVATION_HZ := 15.0
const CONTROL_TIMEOUT_SECONDS := 0.5
const CONTROL_RATE_LIMIT := 60
const MAX_FRAME_HZ := 10.0
const DEFAULT_FRAME_HZ := 5.0

var _server := TCPServer.new()
var _peers: Dictionary[int, Dictionary] = {}
var _slot_to_peer: Dictionary[int, int] = {}
var _arena: Node
var _match_id := ""
var _next_peer_id := 1
var _bind_address := DEFAULT_BIND_ADDRESS
var _port := DEFAULT_PORT
var _listening := false
var _listen_error := OK


func _ready() -> void:
	# 暂停时仍接收网络消息，避免恢复后把积压的控制当作新输入。
	process_mode = Node.PROCESS_MODE_ALWAYS
	_read_network_overrides()
	_start_listener()


func _process(_delta: float) -> void:
	var now := _now()
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if not _peers.has(peer_id):
			continue
		_poll_peer(peer_id, now)
	_accept_connections()
	peer_ids = _peers.keys()
	for peer_id: int in peer_ids:
		if _peers.has(peer_id):
			_send_observation_if_due(peer_id, now)


func _exit_tree() -> void:
	_listening = false
	_server.stop()
	for peer_id: int in _peers.keys():
		var peer: Dictionary = _peers[peer_id]
		var socket: WebSocketPeer = peer["socket"]
		socket.close(1001, "server_shutdown")
	_peers.clear()
	_slot_to_peer.clear()


func attach_arena(arena: Node) -> void:
	if not is_instance_valid(arena):
		return
	if is_instance_valid(_arena) and _arena != arena:
		_finish_match("arena_replaced")
	_arena = arena
	_match_id = "%d-%d-%d" % [int(Time.get_unix_time_from_system()), arena.get_instance_id(), randi()]
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if not _peers.has(peer_id):
			continue
		var peer: Dictionary = _peers[peer_id]
		peer["slot"] = -1
		_reset_peer_control(peer)
		_peers[peer_id] = peer
	_slot_to_peer.clear()
	if not _listening:
		_start_listener()
	_broadcast_available_slots()


func detach_arena(arena: Node) -> void:
	if is_instance_valid(_arena) and arena != _arena:
		return
	_finish_match("match_ended")
	_arena = null
	_match_id = ""


func is_listening() -> bool:
	return _listening


func listen_error() -> Error:
	return _listen_error


func endpoint() -> String:
	return "%s:%d" % [_bind_address, _port]


func available_slots() -> Array[int]:
	var result: Array[int] = []
	if not is_instance_valid(_arena) or not _arena.has_method("external_agent_slots"):
		return result
	var slots: PackedInt32Array = _arena.external_agent_slots()
	for slot in slots:
		if not _slot_to_peer.has(slot):
			result.append(slot)
	return result


func is_slot_claimed(slot: int) -> bool:
	return _slot_to_peer.has(slot)


func get_control(slot: int) -> Dictionary:
	var peer_id := int(_slot_to_peer.get(slot, -1))
	if peer_id < 0 or not _peers.has(peer_id):
		return {"throttle": 0.0, "steering": 0.0, "fire": false}
	var peer: Dictionary = _peers[peer_id]
	var now := _now()
	var last_control := float(peer["last_control_at"])
	var fresh := last_control >= 0.0 and now - last_control <= CONTROL_TIMEOUT_SECONDS
	var fire := bool(peer["fire_pending"]) if fresh else false
	peer["fire_pending"] = false
	if not fresh:
		peer["throttle"] = 0.0
		peer["steering"] = 0.0
	_peers[peer_id] = peer
	return {
		"throttle": float(peer["throttle"]),
		"steering": float(peer["steering"]),
		"fire": fire,
	}


func clear_slot(slot: int) -> void:
	var peer_id := int(_slot_to_peer.get(slot, -1))
	if peer_id < 0 or not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	_reset_peer_control(peer)
	_peers[peer_id] = peer


func _read_network_overrides() -> void:
	var bind_override := OS.get_environment("TANK_AGENT_BIND").strip_edges()
	if not bind_override.is_empty():
		_bind_address = bind_override
	var port_override := OS.get_environment("TANK_AGENT_PORT").strip_edges()
	if port_override.is_valid_int():
		_port = clampi(int(port_override), 1, 65535)


func _start_listener() -> void:
	if _listening:
		return
	_listen_error = _server.listen(_port, _bind_address)
	_listening = _listen_error == OK
	if not _listening:
		push_warning("外部 AI WebSocket 无法监听 %s: %s" % [endpoint(), error_string(_listen_error)])


func _accept_connections() -> void:
	while _server.is_connection_available():
		var stream := _server.take_connection()
		if _peers.size() >= MAX_CONNECTIONS:
			stream.disconnect_from_host()
			continue
		var socket := WebSocketPeer.new()
		socket.inbound_buffer_size = MAX_MESSAGE_BYTES * 2
		socket.outbound_buffer_size = 4 * 1024 * 1024
		socket.max_queued_packets = 16
		var error := socket.accept_stream(stream)
		if error != OK:
			stream.disconnect_from_host()
			continue
		var peer_id := _next_peer_id
		_next_peer_id += 1
		_peers[peer_id] = {
			"socket": socket,
			"connected_at": _now(),
			"hello": false,
			"slot": -1,
			"seq": -1,
			"last_control_at": -1.0,
			"throttle": 0.0,
			"steering": 0.0,
			"fire_pending": false,
			"include_frame": true,
			"frame_hz": DEFAULT_FRAME_HZ,
			"next_frame_at": 0.0,
			"next_observation_at": 0.0,
			"observation_seq": 0,
			"rate_window_start": _now(),
			"control_count": 0,
		}


func _poll_peer(peer_id: int, now: float) -> void:
	var peer: Dictionary = _peers[peer_id]
	var socket: WebSocketPeer = peer["socket"]
	socket.poll()
	var state := socket.get_ready_state()
	if state == WebSocketPeer.STATE_CLOSED:
		_remove_peer(peer_id)
		return
	if state != WebSocketPeer.STATE_OPEN:
		if now - float(peer["connected_at"]) > 8.0:
			socket.close(1002, "handshake_timeout")
			_remove_peer(peer_id)
		return
	var processed := 0
	while socket.get_available_packet_count() > 0 and processed < MAX_INBOUND_PACKETS_PER_POLL:
		processed += 1
		var packet := socket.get_packet()
		if packet.size() > MAX_MESSAGE_BYTES:
			_send_error(peer_id, "message_too_large", "消息超过 16 KiB 限制。", true)
			return
		var text := packet.get_string_from_utf8()
		var parsed: Variant = JSON.parse_string(text)
		if not (parsed is Dictionary):
			_send_error(peer_id, "invalid_json", "消息必须是 JSON 对象。")
			continue
		_handle_message(peer_id, parsed, now)


func _handle_message(peer_id: int, payload: Dictionary, now: float) -> void:
	if not _peers.has(peer_id):
		return
	var message_type := str(payload.get("type", ""))
	match message_type:
		"hello":
			_handle_hello(peer_id, payload)
		"claim":
			_handle_claim(peer_id, payload)
		"control":
			_handle_control(peer_id, payload, now)
		"set_observation":
			_handle_observation_settings(peer_id, payload)
		"ping":
			_send_json(peer_id, {"type": "pong", "server_time": _now()})
		_:
			_send_error(peer_id, "unknown_message", "未知消息类型：%s" % message_type)


func _handle_hello(peer_id: int, payload: Dictionary) -> void:
	var protocol: Variant = payload.get("protocol", 0)
	if not _is_integer(protocol) or int(protocol) != PROTOCOL_VERSION:
		_send_error(peer_id, "protocol_mismatch", "仅支持协议版本 %d。" % PROTOCOL_VERSION, true)
		return
	var peer: Dictionary = _peers[peer_id]
	peer["hello"] = true
	_peers[peer_id] = peer
	_send_json(peer_id, {
		"type": "hello_ack",
		"protocol": PROTOCOL_VERSION,
		"available_slots": available_slots(),
		"observation_hz": OBSERVATION_HZ,
		"control_rate_hz": CONTROL_RATE_LIMIT,
		"control_timeout_ms": int(CONTROL_TIMEOUT_SECONDS * 1000.0),
	})


func _handle_claim(peer_id: int, payload: Dictionary) -> void:
	var peer: Dictionary = _peers[peer_id]
	if not bool(peer["hello"]):
		_send_error(peer_id, "hello_required", "认领席位前请先发送 hello。")
		return
	if int(peer["slot"]) >= 0:
		_send_error(peer_id, "already_claimed", "每条连接只能认领一个席位。")
		return
	var requested_match := str(payload.get("match_id", ""))
	if not requested_match.is_empty() and requested_match != _match_id:
		_send_error(peer_id, "match_mismatch", "对局标识已失效，请重新连接。")
		return
	if not is_instance_valid(_arena) or _match_id.is_empty():
		_send_error(peer_id, "match_not_ready", "对局尚未开始。")
		return
	var requested_slot: Variant = payload.get("slot", -1)
	if not _is_integer(requested_slot):
		_send_error(peer_id, "invalid_claim", "slot 必须是整数。")
		return
	var slot := int(requested_slot)
	if not available_slots().has(slot):
		_send_error(peer_id, "slot_unavailable", "该席位不存在、不是外部 AI，或已被认领。")
		return
	peer["slot"] = slot
	peer["seq"] = -1
	peer["next_observation_at"] = 0.0
	_reset_peer_control(peer)
	_peers[peer_id] = peer
	_slot_to_peer[slot] = peer_id
	var team := int(payload.get("team", -1))
	if _arena.has_method("external_agent_team"):
		team = int(_arena.external_agent_team(slot))
	var map_snapshot: Dictionary = _arena.external_agent_map_snapshot()
	_send_json(peer_id, {
		"type": "claim_ack",
		"slot": slot,
		"team": team,
		"match_id": _match_id,
		"map": map_snapshot,
		"control": {
			"throttle_range": [-1.0, 1.0],
			"steering_range": [-1.0, 1.0],
			"fire": "per_request",
		},
	})
	_broadcast_available_slots()


func _handle_control(peer_id: int, payload: Dictionary, now: float) -> void:
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot < 0:
		_send_error(peer_id, "claim_required", "发送控制前请先认领外部 AI 席位。")
		return
	var requested_match := str(payload.get("match_id", ""))
	if not requested_match.is_empty() and requested_match != _match_id:
		_send_error(peer_id, "match_mismatch", "控制命令不属于当前对局。")
		return
	var requested_seq: Variant = payload.get("seq", -1)
	if not _is_integer(requested_seq):
		_send_error(peer_id, "invalid_control", "seq 必须是整数。")
		return
	var seq := int(requested_seq)
	if seq <= int(peer["seq"]):
		_send_error(peer_id, "sequence_rejected", "控制序号必须严格递增。")
		return
	if not _take_control_rate_token(peer, now):
		_send_error(peer_id, "control_rate_limited", "控制频率不得超过 60 Hz。")
		return
	var throttle_value: Variant = payload.get("throttle", 0.0)
	var steering_value: Variant = payload.get("steering", 0.0)
	var fire_value: Variant = payload.get("fire", false)
	if not _is_number(throttle_value) or not _is_number(steering_value) or typeof(fire_value) != TYPE_BOOL:
		_send_error(peer_id, "invalid_control", "throttle/steering 必须是数值，fire 必须是布尔值。")
		return
	var throttle := float(throttle_value)
	var steering := float(steering_value)
	if not is_finite(throttle) or not is_finite(steering):
		_send_error(peer_id, "invalid_control", "throttle 和 steering 必须是有限数值。")
		return
	peer["seq"] = seq
	if get_tree().paused:
		return
	peer["throttle"] = clampf(throttle, -1.0, 1.0)
	peer["steering"] = clampf(steering, -1.0, 1.0)
	var pending := bool(peer["fire_pending"]) and now - float(peer["last_control_at"]) <= CONTROL_TIMEOUT_SECONDS
	peer["fire_pending"] = pending or bool(fire_value)
	peer["last_control_at"] = now
	_peers[peer_id] = peer


func _handle_observation_settings(peer_id: int, payload: Dictionary) -> void:
	var include_value: Variant = payload.get("include_frame", true)
	var frame_hz_value: Variant = payload.get("frame_hz", DEFAULT_FRAME_HZ)
	if typeof(include_value) != TYPE_BOOL or not _is_number(frame_hz_value):
		_send_error(peer_id, "invalid_observation", "include_frame 必须是布尔值，frame_hz 必须是数值。")
		return
	var frame_hz := float(frame_hz_value)
	if not is_finite(frame_hz):
		_send_error(peer_id, "invalid_observation", "frame_hz 必须是有限数值。")
		return
	var peer: Dictionary = _peers[peer_id]
	peer["include_frame"] = bool(include_value)
	peer["frame_hz"] = clampf(frame_hz, 0.0, MAX_FRAME_HZ)
	peer["next_frame_at"] = 0.0
	_peers[peer_id] = peer
	_send_json(peer_id, {
		"type": "observation_settings_ack",
		"include_frame": bool(peer["include_frame"]),
		"frame_hz": float(peer["frame_hz"]),
	})


func _is_number(value: Variant) -> bool:
	return typeof(value) == TYPE_INT or typeof(value) == TYPE_FLOAT


func _is_integer(value: Variant) -> bool:
	if typeof(value) == TYPE_INT:
		return true
	if typeof(value) != TYPE_FLOAT:
		return false
	var number := float(value)
	return is_finite(number) and is_equal_approx(number, roundf(number)) \
		and absf(number) <= 9007199254740992.0


func _take_control_rate_token(peer: Dictionary, now: float) -> bool:
	if now - float(peer["rate_window_start"]) >= 1.0:
		peer["rate_window_start"] = now
		peer["control_count"] = 0
	if int(peer["control_count"]) >= CONTROL_RATE_LIMIT:
		return false
	peer["control_count"] = int(peer["control_count"]) + 1
	return true


func _send_observation_if_due(peer_id: int, now: float) -> void:
	if not is_instance_valid(_arena):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot < 0 or now < float(peer["next_observation_at"]):
		return
	var include_frame := bool(peer["include_frame"]) and float(peer["frame_hz"]) > 0.0 \
		and now >= float(peer["next_frame_at"])
	if not _arena.has_method("external_agent_observation"):
		return
	var observation: Variant = _arena.external_agent_observation(slot, include_frame)
	if not (observation is Dictionary):
		return
	var observation_dict: Dictionary = observation
	peer["observation_seq"] = int(peer["observation_seq"]) + 1
	observation_dict["type"] = "observation"
	observation_dict["seq"] = int(peer["observation_seq"])
	observation_dict["match_id"] = _match_id
	observation_dict["include_frame"] = include_frame
	if include_frame:
		var frame_interval := 1.0 / float(peer["frame_hz"])
		peer["next_frame_at"] = now + frame_interval
	peer["next_observation_at"] = now + 1.0 / OBSERVATION_HZ
	_peers[peer_id] = peer
	_send_json(peer_id, observation_dict)


func _send_error(peer_id: int, code: String, message: String, close := false) -> void:
	_send_json(peer_id, {"type": "error", "code": code, "message": message})
	if close and _peers.has(peer_id):
		var peer: Dictionary = _peers[peer_id]
		var socket: WebSocketPeer = peer["socket"]
		socket.close(1008, code)


func _send_json(peer_id: int, payload: Dictionary) -> bool:
	if not _peers.has(peer_id):
		return false
	var peer: Dictionary = _peers[peer_id]
	var socket: WebSocketPeer = peer["socket"]
	if socket.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return false
	var text := JSON.stringify(payload)
	if socket.send_text(text) != OK:
		_remove_peer(peer_id, false)
		return false
	return true


func _broadcast_available_slots() -> void:
	var message := {
		"type": "available_slots_changed",
		"available_slots": available_slots(),
		"match_id": _match_id,
	}
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if not _peers.has(peer_id):
			continue
		var peer: Dictionary = _peers[peer_id]
		if bool(peer["hello"]):
			_send_json(peer_id, message)


func _finish_match(reason: String) -> void:
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if not _peers.has(peer_id):
			continue
		var peer: Dictionary = _peers[peer_id]
		var slot := int(peer["slot"])
		if slot < 0:
			continue
		peer["slot"] = -1
		_reset_peer_control(peer)
		_peers[peer_id] = peer
		_send_json(peer_id, {
			"type": "match_end",
			"reason": reason,
			"match_id": _match_id,
			"slot": slot,
		})
	_slot_to_peer.clear()


func _reset_peer_control(peer: Dictionary) -> void:
	peer["seq"] = -1
	peer["last_control_at"] = -1.0
	peer["throttle"] = 0.0
	peer["steering"] = 0.0
	peer["fire_pending"] = false


func _remove_peer(peer_id: int, notify := true) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot >= 0 and int(_slot_to_peer.get(slot, -1)) == peer_id:
		_slot_to_peer.erase(slot)
	_peers.erase(peer_id)
	if notify and is_inside_tree():
		call_deferred("_broadcast_available_slots")


func _now() -> float:
	return Time.get_ticks_msec() / 1000.0
