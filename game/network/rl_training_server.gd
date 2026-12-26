extends Node

const PROTOCOL_VERSION := 1
const DEFAULT_PORT := 27045
const BIND_ADDRESS := "127.0.0.1"
const MAX_CONNECTIONS := 4
const MAX_MESSAGE_BYTES := 64 * 1024
const MAX_RECEIVE_BUFFER_BYTES := 256 * 1024
const MAX_SEND_BUFFER_BYTES := 2 * 1024 * 1024
const MAX_INBOUND_PACKETS_PER_POLL := 64
const DEFAULT_STATE_HZ := 60.0
const MAX_STATE_HZ := 120.0
const DEFAULT_FRAME_HZ := 10.0
const MAX_FRAME_HZ := 20.0
const CONTROL_TIMEOUT_SECONDS := 0.5
const CONTROL_RATE_LIMIT := 240

var _server := TCPServer.new()
var _peers: Dictionary[int, Dictionary] = {}
var _slot_to_peer: Dictionary[int, int] = {}
var _arena: Node
var _match_id := ""
var _next_peer_id := 1
var _port := DEFAULT_PORT
var _listening := false
var _listen_error := OK
var _can_capture_frames := false
var _fixed_step_peer := -1
var _pending_step_seq := -1


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_can_capture_frames = DisplayServer.get_name() != "headless"
	var port_override := OS.get_environment("TANK_RL_PORT").strip_edges()
	if port_override.is_valid_int():
		_port = clampi(int(port_override), 1, 65535)


func _process(_delta: float) -> void:
	var now := _now()
	# 先清理上一帧已经断开的连接，再接受新连接。每局切换时训练端会快速
	# 重连，避免旧连接暂时占满 MAX_CONNECTIONS 而拒绝新会话。
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if _peers.has(peer_id):
			_poll_peer(peer_id, now)
	_accept_connections()
	peer_ids = _peers.keys()
	for peer_id: int in peer_ids:
		if _peers.has(peer_id):
			_flush_output(peer_id)
			if not _peers.has(peer_id):
				continue
			if peer_id == _fixed_step_peer and _pending_step_seq >= 0:
				if is_instance_valid(_arena) and not _arena.rl_step_running():
					var sequence := _pending_step_seq
					_pending_step_seq = -1
					_send_state_if_due(peer_id, now, sequence)
			else:
				_send_state_if_due(peer_id, now)


func _exit_tree() -> void:
	_listening = false
	_server.stop()
	for peer_id: int in _peers.keys():
		var peer: Dictionary = _peers[peer_id]
		var stream: StreamPeerTCP = peer["stream"]
		stream.disconnect_from_host()
	_peers.clear()


func attach_arena(arena: Node) -> void:
	if not is_instance_valid(arena):
		return
	if is_instance_valid(_arena) and _arena != arena:
		_finish_match("arena_replaced")
	_arena = arena
	_match_id = "%d-%d-%d" % [int(Time.get_unix_time_from_system()), arena.get_instance_id(), randi()]
	_slot_to_peer.clear()
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		# 上一局切换期间训练端可能正在断开，发送欢迎包会同步移除失效连接。
		if not _peers.has(peer_id):
			continue
		var peer: Dictionary = _peers[peer_id]
		peer["slot"] = -1
		_reset_peer_control(peer)
		_peers[peer_id] = peer
		_send_welcome(peer_id)
	if not _listening:
		_start_listener()
	_broadcast_available_slots()


func detach_arena(arena: Node) -> void:
	if is_instance_valid(_arena) and arena != _arena:
		return
	_finish_match("match_ended")
	_arena = null
	_match_id = ""
	_broadcast_available_slots()


func is_listening() -> bool:
	return _listening


func listen_error() -> Error:
	return _listen_error


func endpoint() -> String:
	return "%s:%d" % [BIND_ADDRESS, _port]


func available_slots() -> Array[int]:
	var result: Array[int] = []
	if _fixed_step_peer >= 0 or not is_instance_valid(_arena) or not _arena.has_method("rl_training_slots"):
		return result
	var slots: PackedInt32Array = _arena.rl_training_slots()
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
	if fresh:
		peer["applied_control_seq"] = peer["seq"]
	else:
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
	peer["last_control_at"] = -1.0
	peer["throttle"] = 0.0
	peer["steering"] = 0.0
	peer["fire_pending"] = false
	_peers[peer_id] = peer


func _start_listener() -> void:
	if _listening:
		return
	_listen_error = _server.listen(_port, BIND_ADDRESS)
	_listening = _listen_error == OK
	if not _listening:
		push_warning("强化学习 TCP 接口无法监听 %s: %s" % [endpoint(), error_string(_listen_error)])


func _accept_connections() -> void:
	if not _listening:
		return
	while _server.is_connection_available():
		var stream := _server.take_connection()
		if _peers.size() >= MAX_CONNECTIONS:
			stream.disconnect_from_host()
			continue
		var peer_id := _next_peer_id
		_next_peer_id += 1
		_peers[peer_id] = {
			"stream": stream,
			"connected_at": _now(),
			"slot": -1,
			"seq": -1,
			"applied_control_seq": -1,
			"last_control_at": -1.0,
			"throttle": 0.0,
			"steering": 0.0,
			"fire_pending": false,
			"receive_buffer": PackedByteArray(),
			"send_buffer": PackedByteArray(),
			"state_hz": DEFAULT_STATE_HZ,
			"frame_hz": DEFAULT_FRAME_HZ,
			"include_frame": _can_capture_frames,
			"next_state_at": 0.0,
			"next_frame_at": 0.0,
			"state_seq": 0,
			"rate_window_start": _now(),
			"control_count": 0,
		}
		_send_welcome(peer_id)


func _poll_peer(peer_id: int, now: float) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var stream: StreamPeerTCP = peer["stream"]
	stream.poll()
	if stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_remove_peer(peer_id)
		return

	var available := mini(stream.get_available_bytes(), MAX_RECEIVE_BUFFER_BYTES)
	if available > 0:
		var read_result: Array = stream.get_partial_data(available)
		if int(read_result[0]) != OK:
			_remove_peer(peer_id)
			return
		var buffer: PackedByteArray = peer["receive_buffer"]
		buffer.append_array(read_result[1])
		if buffer.size() > MAX_RECEIVE_BUFFER_BYTES:
			_send_error(peer_id, "message_too_large", "接收缓冲区超过限制。", true)
			return
		peer["receive_buffer"] = buffer

	var parsed_count := 0
	while parsed_count < MAX_INBOUND_PACKETS_PER_POLL:
		var buffer: PackedByteArray = peer["receive_buffer"]
		if buffer.size() < 4:
			break
		var payload_size := (
			(int(buffer[0]) << 24)
			| (int(buffer[1]) << 16)
			| (int(buffer[2]) << 8)
			| int(buffer[3])
		)
		if payload_size <= 0 or payload_size > MAX_MESSAGE_BYTES:
			_send_error(peer_id, "message_too_large", "单条消息超过 64 KiB。", true)
			return
		if buffer.size() < payload_size + 4:
			break
		var payload_bytes := buffer.slice(4, payload_size + 4)
		peer["receive_buffer"] = buffer.slice(payload_size + 4)
		parsed_count += 1
		var text := payload_bytes.get_string_from_utf8()
		var message: Variant = JSON.parse_string(text)
		if not (message is Dictionary):
			_send_error(peer_id, "invalid_json", "消息必须是 UTF-8 JSON 对象。", true)
			return
		var message_dict: Dictionary = message
		_handle_message(peer_id, message_dict, now)
		if not _peers.has(peer_id):
			return


func _handle_message(peer_id: int, payload: Dictionary, now: float) -> void:
	var message_type := str(payload.get("type", ""))
	match message_type:
		"hello":
			_send_welcome(peer_id)
		"claim":
			_handle_claim(peer_id, payload)
		"release":
			_handle_release(peer_id)
		"control":
			_handle_control(peer_id, payload, now)
		"step":
			_handle_step(peer_id, payload)
		"set_observation":
			_handle_observation_settings(peer_id, payload)
		"set_training_target":
			_handle_training_target(peer_id, payload)
		"next_round":
			_handle_next_round(peer_id, payload, false)
		"restart_round":
			_handle_next_round(peer_id, payload, true)
		"ping":
			_send_json(peer_id, {"type": "pong", "server_time": now})
		_:
			_send_error(peer_id, "unknown_message", "未知消息类型：%s" % message_type)


func _handle_claim(peer_id: int, payload: Dictionary) -> void:
	if not _peers.has(peer_id):
		return
	var slot_value: Variant = payload.get("slot")
	if not _is_integer(slot_value):
		_send_error(peer_id, "invalid_slot", "slot 必须是整数。")
		return
	var slot := int(slot_value)
	var fixed_step: Variant = payload.get("fixed_step", false)
	if typeof(fixed_step) != TYPE_BOOL:
		_send_error(peer_id, "invalid_claim", "fixed_step 必须是布尔值。")
		return
	if _fixed_step_peer >= 0 or (fixed_step and not _slot_to_peer.is_empty()):
		_send_error(peer_id, "match_in_use", "固定步进训练需要独占该对局。")
		return
	if not available_slots().has(slot):
		var code := "match_not_ready" if not is_instance_valid(_arena) else "slot_unavailable"
		var message := "当前没有可认领的强化学习席位。" if not is_instance_valid(_arena) else "该席位不存在、不是强化学习，或已被认领。"
		_send_error(peer_id, code, message)
		return
	var peer: Dictionary = _peers[peer_id]
	var old_slot := int(peer["slot"])
	if old_slot >= 0 and int(_slot_to_peer.get(old_slot, -1)) == peer_id:
		_slot_to_peer.erase(old_slot)
	peer["slot"] = slot
	peer["seq"] = -1
	peer["last_control_at"] = -1.0
	peer["state_seq"] = 0
	peer["next_state_at"] = 0.0
	peer["next_frame_at"] = 0.0
	_reset_peer_control(peer)
	_peers[peer_id] = peer
	_slot_to_peer[slot] = peer_id
	if fixed_step:
		_fixed_step_peer = peer_id
	else:
		_arena.set_rl_streaming(true)
	var team := int(_arena.rl_training_team(slot)) if _arena.has_method("rl_training_team") else -1
	_send_json(peer_id, {
		"type": "claim_ack",
		"protocol": PROTOCOL_VERSION,
		"slot": slot,
		"team": team,
		"match_id": _match_id,
		"state_hz": float(peer["state_hz"]),
		"include_frame": bool(peer["include_frame"]),
		"frame_hz": float(peer["frame_hz"]),
		"control": {
			"throttle_range": [-1.0, 1.0],
			"steering_range": [-1.0, 1.0],
			"fire": "per_request",
			"timeout_ms": roundi(CONTROL_TIMEOUT_SECONDS * 1000.0),
		},
	})
	_broadcast_available_slots()


func _handle_release(peer_id: int) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot >= 0 and int(_slot_to_peer.get(slot, -1)) == peer_id:
		_slot_to_peer.erase(slot)
	_update_step_owner(peer_id)
	peer["slot"] = -1
	_reset_peer_control(peer)
	_peers[peer_id] = peer
	_send_json(peer_id, {"type": "release_ack", "slot": slot})
	_broadcast_available_slots()


func _handle_control(peer_id: int, payload: Dictionary, now: float) -> void:
	if not _peers.has(peer_id):
		return
	if peer_id == _fixed_step_peer:
		_send_error(peer_id, "step_required", "固定步进训练请使用 step 消息。")
		return
	var peer: Dictionary = _peers[peer_id]
	if int(peer["slot"]) < 0:
		_send_error(peer_id, "claim_required", "请先认领强化学习席位。")
		return
	var match_value: Variant = payload.get("match_id", _match_id)
	if typeof(match_value) != TYPE_STRING or str(match_value) != _match_id:
		_send_error(peer_id, "match_mismatch", "控制消息属于旧对局。")
		return
	var seq_value: Variant = payload.get("seq")
	if not _is_integer(seq_value):
		_send_error(peer_id, "invalid_control", "seq 必须是整数。")
		return
	var sequence := int(seq_value)
	if sequence <= int(peer["seq"]):
		_send_error(peer_id, "sequence_rejected", "seq 必须严格递增。")
		return
	if not _take_control_rate_token(peer, now):
		_send_error(peer_id, "control_rate_limited", "控制频率超过 240 Hz。")
		return

	var action: Dictionary = payload
	var action_value: Variant = payload.get("action")
	if action_value is Dictionary:
		action = action_value
	var throttle_value: Variant = action.get("throttle", 0.0)
	var steering_value: Variant = action.get("steering", 0.0)
	var fire_value: Variant = action.get("fire", false)
	if not _is_number(throttle_value) or not _is_number(steering_value) or typeof(fire_value) != TYPE_BOOL:
		_send_error(peer_id, "invalid_control", "throttle/steering 必须是有限数值，fire 必须是布尔值。")
		return
	var throttle := float(throttle_value)
	var steering := float(steering_value)
	if not is_finite(throttle) or not is_finite(steering):
		_send_error(peer_id, "invalid_control", "throttle/steering 必须是有限数值。")
		return
	peer["seq"] = sequence
	peer["throttle"] = clampf(throttle, -1.0, 1.0)
	peer["steering"] = clampf(steering, -1.0, 1.0)
	peer["fire_pending"] = bool(peer["fire_pending"]) or bool(fire_value)
	peer["last_control_at"] = now
	_peers[peer_id] = peer


func _handle_step(peer_id: int, payload: Dictionary) -> void:
	if peer_id != _fixed_step_peer or not is_instance_valid(_arena):
		_send_error(peer_id, "claim_required", "请先认领固定步进训练席位。")
		return
	if str(payload.get("match_id", "")) != _match_id:
		_send_error(peer_id, "match_mismatch", "步进消息属于旧对局。")
		return
	if _pending_step_seq >= 0:
		_send_error(peer_id, "step_pending", "请先等待上一次步进的观测。")
		return
	var peer: Dictionary = _peers[peer_id]
	var sequence: Variant = payload.get("seq")
	var action_values: Variant = payload.get("actions")
	if not _is_integer(sequence) or int(sequence) <= int(peer["seq"]) \
			or not (action_values is Dictionary):
		_send_error(peer_id, "invalid_step", "step 需要递增的 seq 和按席位索引的 actions。")
		return
	var slots: PackedInt32Array = _arena.rl_training_slots()
	var reference_slot := int(peer["slot"])
	var alliance := int(_arena.rl_training_team(reference_slot))
	var actions := {}
	for key: String in action_values:
		var slot := key.to_int()
		var action: Variant = action_values[key]
		if key != str(slot) or not slots.has(slot) or _arena.rl_training_team(slot) != alliance \
				or not (action is Dictionary):
			_send_error(peer_id, "invalid_step", "只能为本队的强化学习席位发送动作。")
			return
		var throttle: Variant = action.get("throttle")
		var steering: Variant = action.get("steering")
		var fire: Variant = action.get("fire")
		if not _is_number(throttle) or not _is_number(steering) or typeof(fire) != TYPE_BOOL \
				or not is_finite(float(throttle)) or not is_finite(float(steering)):
			_send_error(peer_id, "invalid_step", "throttle/steering 必须是有限数值，fire 必须是布尔值。")
			return
		actions[slot] = {"throttle": clampf(float(throttle), -1.0, 1.0),
			"steering": clampf(float(steering), -1.0, 1.0), "fire": fire}
	if not actions.has(reference_slot):
		_send_error(peer_id, "invalid_step", "actions 必须包含已认领的席位。")
		return
	if not _arena.start_rl_step(actions):
		_send_error(peer_id, "step_unavailable", "当前对局无法步进。")
		return
	peer["seq"] = int(sequence)
	_pending_step_seq = int(sequence)


func _handle_next_round(peer_id: int, payload: Dictionary, restart: bool) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot < 0:
		_send_error(peer_id, "claim_required", "请先认领强化学习席位。")
		return
	var match_value: Variant = payload.get("match_id", _match_id)
	if typeof(match_value) != TYPE_STRING or str(match_value) != _match_id:
		_send_error(peer_id, "match_mismatch", "下一局请求属于旧对局。")
		return
	if not is_instance_valid(_arena) or not _arena.has_method("request_rl_next_round"):
		_send_error(peer_id, "match_not_ready", "当前没有可推进的本地训练对局。")
		return
	var training_seed := -1
	if payload.has("seed"):
		var seed_value: Variant = payload["seed"]
		if typeof(seed_value) != TYPE_INT and typeof(seed_value) != TYPE_FLOAT:
			_send_error(peer_id, "invalid_seed", "seed 必须为 0..2147483647 的整数。")
			return
		var seed_number := float(seed_value)
		if not is_finite(seed_number) or seed_number < 0 or seed_number > 2147483647 or seed_number != floor(seed_number):
			_send_error(peer_id, "invalid_seed", "seed 必须为 0..2147483647 的整数。")
			return
		training_seed = int(seed_number)
	if not bool(_arena.request_rl_next_round(slot, restart, training_seed)):
		if restart:
			_send_error(peer_id, "round_not_resettable", "当前无法重开训练对局。")
		else:
			_send_error(peer_id, "round_not_finished", "当前无法进入下一局。")
		return
	_send_json(peer_id, {
		"type": "restart_round_ack" if restart else "next_round_ack",
		"slot": slot,
		"match_id": _match_id,
	})


func _handle_training_target(peer_id: int, payload: Dictionary) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	if int(peer["slot"]) < 0:
		_send_error(peer_id, "claim_required", "请先认领强化学习席位。")
		return
	var match_value: Variant = payload.get("match_id", _match_id)
	if typeof(match_value) != TYPE_STRING or str(match_value) != _match_id:
		_send_error(peer_id, "match_mismatch", "训练目标属于旧对局。")
		return
	var target_value: Variant = payload.get("target_rounds")
	if not _is_integer(target_value) or int(target_value) < 0 \
			or int(target_value) > GameSession.MAX_RL_TARGET_ROUNDS:
		_send_error(peer_id, "invalid_training_target", "target_rounds 必须是 0..2147483647 范围内的整数。")
		return
	if not GameSession.set_rl_training_target(int(target_value)):
		_send_error(peer_id, "training_not_ready", "当前没有本地强化学习对局。")
		return
	_send_json(peer_id, {
		"type": "training_target_ack",
		"current_round": GameSession.rl_training_round,
		"target_rounds": GameSession.rl_target_rounds,
		"match_id": _match_id,
	})


func _handle_observation_settings(peer_id: int, payload: Dictionary) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var include_value: Variant = payload.get("include_frame", peer["include_frame"])
	var state_hz_value: Variant = payload.get("state_hz", peer["state_hz"])
	var frame_hz_value: Variant = payload.get("frame_hz", peer["frame_hz"])
	if typeof(include_value) != TYPE_BOOL or not _is_number(state_hz_value) or not _is_number(frame_hz_value):
		_send_error(peer_id, "invalid_observation", "include_frame 必须是布尔值，state_hz/frame_hz 必须是数值。")
		return
	var state_hz := float(state_hz_value)
	var frame_hz := float(frame_hz_value)
	if not is_finite(state_hz) or not is_finite(frame_hz):
		_send_error(peer_id, "invalid_observation", "state_hz/frame_hz 必须是有限数值。")
		return
	peer["include_frame"] = _can_capture_frames and bool(include_value)
	peer["state_hz"] = 0.0 if state_hz == 0.0 else clampf(state_hz, 1.0, MAX_STATE_HZ)
	peer["frame_hz"] = clampf(frame_hz, 0.0, MAX_FRAME_HZ)
	peer["next_state_at"] = 0.0
	peer["next_frame_at"] = 0.0
	_peers[peer_id] = peer
	_send_json(peer_id, {
		"type": "observation_settings_ack",
		"include_frame": bool(peer["include_frame"]),
		"state_hz": float(peer["state_hz"]),
		"frame_hz": float(peer["frame_hz"]),
	})


func _send_state_if_due(peer_id: int, now: float, step_seq: int = -1) -> void:
	if not is_instance_valid(_arena) or not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	var send_buffer: PackedByteArray = peer["send_buffer"]
	if slot < 0:
		return
	if step_seq < 0:
		if peer_id == _fixed_step_peer and bool(peer.get("initial_state_sent", false)):
			return
		if float(peer["state_hz"]) == 0.0 or not send_buffer.is_empty() or now < float(peer["next_state_at"]):
			return
	var include_frame := bool(peer["include_frame"]) and float(peer["frame_hz"]) > 0.0 \
		and now >= float(peer["next_frame_at"])
	if not _arena.has_method("rl_training_observation"):
		return
	var observation: Variant = _arena.rl_training_observation(slot, include_frame)
	if not (observation is Dictionary):
		return
	var observation_dict: Dictionary = observation
	if observation_dict.is_empty():
		return
	peer["state_seq"] = int(peer["state_seq"]) + 1
	observation_dict["type"] = "observation"
	observation_dict["protocol"] = PROTOCOL_VERSION
	observation_dict["seq"] = int(peer["state_seq"])
	observation_dict["match_id"] = _match_id
	var applied_controls := {}
	for controlled_slot: int in _slot_to_peer:
		var controller: Dictionary = _peers[_slot_to_peer[controlled_slot]]
		applied_controls[str(controlled_slot)] = controller["applied_control_seq"]
	observation_dict["applied_controls"] = applied_controls
	if step_seq >= 0:
		observation_dict["step_seq"] = step_seq
	elif peer_id == _fixed_step_peer and observation_dict.get("phase") != "paused":
		peer["initial_state_sent"] = true
	observation_dict["include_frame"] = include_frame
	peer["next_state_at"] = now + 1.0 / maxf(1.0, float(peer["state_hz"]))
	if include_frame:
		peer["next_frame_at"] = now + 1.0 / maxf(1.0, float(peer["frame_hz"]))
	_peers[peer_id] = peer
	_send_json(peer_id, observation_dict)


func _send_welcome(peer_id: int) -> void:
	_send_json(peer_id, {
		"type": "welcome",
		"protocol": PROTOCOL_VERSION,
		"encoding": "length_prefixed_utf8_json",
		"applied_controls": true,
		"restart_round": true,
		"fixed_step_ticks": GameSession.RL_STEP_TICKS,
		"frame_prefix_bytes": 4,
		"available_slots": available_slots(),
		"match_id": _match_id,
		"state_hz": DEFAULT_STATE_HZ,
		"max_state_hz": MAX_STATE_HZ,
		"frame_hz": DEFAULT_FRAME_HZ,
		"time_scale": GameSession.local_rl_speed if GameSession.local_rl_training else 1.0,
		"training_round": GameSession.rl_training_round if GameSession.local_rl_training else 0,
		"target_rounds": GameSession.rl_target_rounds if GameSession.local_rl_training else 0,
		"training_config": {
			"parallel_games": GameSession.rl_parallel_games,
			"health": GameSession.rl_health,
			"random_maze": GameSession.rl_random_maze,
			"map_density": GameSession.rl_map_density,
			"team_damage": GameSession.rl_team_damage,
			"ammo_per_tank": GameSession.RL_AMMO_PER_TANK,
			"controls": Array(GameSession.rl_controls),
			"alliances": Array(GameSession.rl_teams),
			"time_scale": GameSession.rl_time_scale,
		} if GameSession.local_rl_training else {},
		"max_frame_hz": MAX_FRAME_HZ,
		"control_rate_hz": CONTROL_RATE_LIMIT,
		"control_timeout_ms": roundi(CONTROL_TIMEOUT_SECONDS * 1000.0),
	})


func _send_error(peer_id: int, code: String, message: String, close := false) -> void:
	_send_json(peer_id, {"type": "error", "code": code, "message": message})
	if close and _peers.has(peer_id):
		_remove_peer(peer_id)


func _send_json(peer_id: int, payload: Dictionary) -> bool:
	if not _peers.has(peer_id):
		return false
	var peer: Dictionary = _peers[peer_id]
	var body := JSON.stringify(payload).to_utf8_buffer()
	var packet: PackedByteArray = peer["send_buffer"]
	var offset := packet.size()
	var size := body.size()
	if offset + 4 + size > MAX_SEND_BUFFER_BYTES:
		_remove_peer(peer_id)
		return false
	packet.resize(offset + 4)
	packet[offset] = (size >> 24) & 0xff
	packet[offset + 1] = (size >> 16) & 0xff
	packet[offset + 2] = (size >> 8) & 0xff
	packet[offset + 3] = size & 0xff
	packet.append_array(body)
	peer["send_buffer"] = packet
	return _flush_output(peer_id)


func _flush_output(peer_id: int) -> bool:
	var peer: Dictionary = _peers[peer_id]
	var buffer: PackedByteArray = peer["send_buffer"]
	if buffer.is_empty():
		return true
	var stream: StreamPeerTCP = peer["stream"]
	stream.poll()
	if stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_remove_peer(peer_id)
		return false
	var result := stream.put_partial_data(buffer)
	if int(result[0]) != OK and int(result[0]) != ERR_BUSY:
		_remove_peer(peer_id)
		return false
	var sent := int(result[1])
	if sent > 0:
		peer["send_buffer"] = buffer.slice(sent)
	return true


func _broadcast_available_slots() -> void:
	var message := {
		"type": "available_slots_changed",
		"available_slots": available_slots(),
		"match_id": _match_id,
	}
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if _peers.has(peer_id):
			_send_json(peer_id, message)


func _finish_match(reason: String) -> void:
	_slot_to_peer.clear()
	_update_step_owner(_fixed_step_peer)
	var peer_ids := _peers.keys()
	for peer_id: int in peer_ids:
		if not _peers.has(peer_id):
			continue
		var peer: Dictionary = _peers[peer_id]
		var slot := int(peer["slot"])
		if slot < 0:
			continue
		# 先清除本地绑定，再发送通知。发送失败时连接会被移除，不能重新写回。
		peer["slot"] = -1
		_reset_peer_control(peer)
		_peers[peer_id] = peer
		_send_json(peer_id, {
			"type": "match_end",
			"reason": reason,
			"match_id": _match_id,
			"slot": slot,
		})


func _reset_peer_control(peer: Dictionary) -> void:
	peer["seq"] = -1
	peer["applied_control_seq"] = -1
	peer["last_control_at"] = -1.0
	peer["throttle"] = 0.0
	peer["steering"] = 0.0
	peer["fire_pending"] = false
	peer["initial_state_sent"] = false
	peer["rate_window_start"] = _now()
	peer["control_count"] = 0


func _remove_peer(peer_id: int) -> void:
	if not _peers.has(peer_id):
		return
	var peer: Dictionary = _peers[peer_id]
	var slot := int(peer["slot"])
	if slot >= 0 and int(_slot_to_peer.get(slot, -1)) == peer_id:
		_slot_to_peer.erase(slot)
	_update_step_owner(peer_id)
	var stream: StreamPeerTCP = peer["stream"]
	stream.disconnect_from_host()
	_peers.erase(peer_id)
	if is_inside_tree():
		# 避免发送失败时在广播循环内递归广播并继续删除其他连接。
		call_deferred("_broadcast_available_slots")


func _update_step_owner(peer_id: int) -> void:
	if peer_id >= 0 and peer_id == _fixed_step_peer:
		_fixed_step_peer = -1
		_pending_step_seq = -1
		if is_instance_valid(_arena):
			_arena.stop_rl_step()
	if _slot_to_peer.is_empty() and is_instance_valid(_arena):
		_arena.set_rl_streaming(false)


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


func _now() -> float:
	return Time.get_ticks_msec() / 1000.0
