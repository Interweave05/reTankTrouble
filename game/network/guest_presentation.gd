extends Node2D

const Tank := preload("res://tank/tank.gd")
const SNAPSHOT_HISTORY_LIMIT := 10
const INTERPOLATION_TICKS := 1.5
const DRIVE_TIMEOUT := 0.25

var _team_tanks: Array[Tank]
var _active_teams: Array[int]
var _round_finished := false
var _input_sequence := 0
var _unconfirmed: Array[Vector2] = []
var _needs_correction := false
var _buffer_ticks := INTERPOLATION_TICKS
var _arrival_usec := 0
var _jitter := 0.0
var _missing_ticks := 0
var _flash_until := 0
var _stats: Label
var _latest_tick := -1
var _display_tick := 0.0
var _remote_shots := PackedVector2Array()
var _snapshot_history: Array[Dictionary] = []


func _init(tanks: Array[Tank], slots: Array[int]) -> void:
	_team_tanks = tanks
	_active_teams = slots
	z_index = 1


func has_snapshot() -> bool:
	return _latest_tick >= 0


func _process(delta: float) -> void:
	if not _round_finished and _latest_tick >= 0:
		# 按主机物理帧播放，轻微调速吸收网络抖动，缺包时停在最新可信位置。
		var drift := _latest_tick - _display_tick - _buffer_ticks
		var speed := clampf(1.0 + drift * 0.08, 0.9, 1.15)
		_display_tick = minf(_latest_tick, _display_tick + delta * Engine.physics_ticks_per_second * speed)
		_update_remote_presentation()


func can_control(slot: int) -> bool:
	if _round_finished or _snapshot_history.is_empty() or slot < 0 or slot >= _team_tanks.size():
		return false
	var latest: PackedFloat32Array = _snapshot_history.back()["tanks"]
	return latest[slot * 4 + 3] > 0


func step(delta: float, read_drive: Callable, fire: bool, can_flash: bool) -> void:
	var slot := GameSession.local_slot
	if not can_control(slot):
		return
	var tank := _team_tanks[slot]
	if _needs_correction:
		_needs_correction = false
		var states: PackedFloat32Array = _snapshot_history.back()["tanks"]
		var base := slot * 4
		tank.position = Vector2(states[base], states[base + 1])
		tank.rotation = states[base + 2]
		for previous in _unconfirmed:
			tank.set_drive(previous.x, previous.y)
			tank.move_drive(delta)

	var drive: Vector2 = read_drive.call(slot)
	_input_sequence += 1
	if fire:
		GameSession.fire_player.rpc_id(1, GameSession.epoch, slot, _input_sequence, drive)
		if can_flash and Time.get_ticks_msec() >= _flash_until and _below_active_limit(slot):
			_flash_until = Time.get_ticks_msec() + roundi(tank.fire_interval * 1000.0)
			show_instant_hit(to_local(tank.get_node("Muzzle").global_position))
	else:
		GameSession.drive_player.rpc_id(1, GameSession.epoch, slot, _input_sequence, drive)
	GameSession.flush_gameplay()
	if _unconfirmed.size() >= ceili(DRIVE_TIMEOUT * Engine.physics_ticks_per_second):
		_unconfirmed.pop_front()
		_unconfirmed.append(drive)
		return
	_unconfirmed.append(drive)
	tank.set_drive(drive.x, drive.y)
	tank.move_drive(delta)


func _below_active_limit(slot: int) -> bool:
	var limit: int = GameSession.match_rules.active_limit
	if limit == 0:
		return true
	var shots: Dictionary = _snapshot_history.back()["shots"]
	for shot: PackedVector2Array in shots.values():
		if int(shot[1].x) == slot:
			limit -= 1
	return limit > 0


func toggle_stats(hud: CanvasLayer) -> void:
	if _stats == null:
		_stats = Label.new()
		_stats.position = Vector2(30, 10)
		_stats.add_theme_color_override("font_color", Color("#283527"))
		hud.add_child(_stats)
	else:
		_stats.visible = not _stats.visible


func _track_arrival(tick: int) -> void:
	var now := Time.get_ticks_usec()
	var hz := Engine.physics_ticks_per_second
	if _latest_tick >= 0:
		var gap := tick - _latest_tick
		_missing_ticks += gap - 1
		var error := absf((now - _arrival_usec) * hz / 1000000.0 - gap)
		_jitter = lerpf(_jitter, minf(error, 5.0), 0.1)
		var target := clampf(1.25 + _jitter * 2.0 + gap - 1, 1.25, 5.0)
		_buffer_ticks = lerpf(_buffer_ticks, target, 0.45 if target > _buffer_ticks else 0.025)
	_arrival_usec = now
	if _stats != null and _stats.visible:
		var peer := multiplayer.multiplayer_peer as ENetMultiplayerPeer
		if peer != null and peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED:
			var ping := peer.get_peer(1).get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME)
			_stats.text = "RTT %d ms   抖动 %.1f ms   缓冲 %.1f 帧   缺帧 %d   待确认 %d" % [
				ping, _jitter * 1000.0 / hz, _buffer_ticks, _missing_ticks, _unconfirmed.size()]


static func pack_point(point: Vector2) -> int:
	return (roundi(point.x * 16) << 16) | (roundi(point.y * 16) & 0xffff)


static func _unpack_point(value: int) -> Vector2:
	return Vector2(value >> 16, ((value & 0xffff) ^ 0x8000) - 0x8000) / 16.0


static func decode_shots(data: PackedInt32Array) -> Dictionary:
	var shots := {}
	var cursor := 0
	while cursor < data.size():
		var header := data[cursor]
		var count := header & 7
		if cursor + 1 + count >= data.size():
			return {}
		var shot := PackedVector2Array([_unpack_point(data[cursor + 1]), Vector2((header >> 3) & 3, 0)])
		cursor += 2
		for i in range(count):
			shot.append(_unpack_point(data[cursor + i]))
		cursor += count
		shots[header >> 5] = shot
	return shots


func apply_snapshot(tick: int, acknowledged: int, tanks: PackedFloat32Array, shots: PackedInt32Array) -> void:
	if _round_finished or tick <= _latest_tick or tanks.size() != _team_tanks.size() * 4:
		return
	_track_arrival(tick)
	if _latest_tick < 0 or tick - _display_tick > SNAPSHOT_HISTORY_LIMIT:
		_display_tick = tick - _buffer_ticks
	_latest_tick = tick
	while not _unconfirmed.is_empty() and _input_sequence - _unconfirmed.size() < acknowledged:
		_unconfirmed.pop_front()
	_needs_correction = true
	_snapshot_history.append({
		"tick": tick,
		"tanks": tanks,
		"shots": decode_shots(shots),
	})
	if _snapshot_history.size() > SNAPSHOT_HISTORY_LIMIT:
		_snapshot_history.pop_front()


func _apply_health(tanks: PackedFloat32Array) -> void:
	for team in _active_teams:
		var tank := _team_tanks[team]
		tank.take_damage(tank.health - int(tanks[team * 4 + 3]))


func _update_remote_presentation() -> void:
	if _snapshot_history.is_empty():
		return
	var from: Dictionary = _snapshot_history[0]
	var to := from
	for index in range(1, _snapshot_history.size()):
		var next: Dictionary = _snapshot_history[index]
		if float(next["tick"]) >= _display_tick:
			from = _snapshot_history[index - 1]
			to = next
			break
		to = next
	var duration := float(to["tick"]) - float(from["tick"])
	var blend := 1.0
	if duration > 0.0:
		blend = clampf((_display_tick - float(from["tick"])) / duration, 0.0, 1.0)
	var from_tanks: PackedFloat32Array = from["tanks"]
	var to_tanks: PackedFloat32Array = to["tanks"]
	var displayed_tanks := to_tanks if blend >= 1.0 else from_tanks
	for team in range(_team_tanks.size()):
		if team == GameSession.local_slot and not _round_finished and displayed_tanks[team * 4 + 3] > 0:
			continue
		var base := team * 4
		_team_tanks[team].position = Vector2(
			lerpf(from_tanks[base], to_tanks[base], blend),
			lerpf(from_tanks[base + 1], to_tanks[base + 1], blend)
		)
		_team_tanks[team].rotation = lerp_angle(from_tanks[base + 2], to_tanks[base + 2], blend)
	_apply_health(displayed_tanks)
	var from_shots: Dictionary = from["shots"]
	var to_shots: Dictionary = to["shots"]
	_remote_shots = PackedVector2Array()
	# 在插值时间到达下一帧时再切换弹丸集合，避免提前出现或消失。
	var visible_shots := to_shots if blend >= 1.0 else from_shots
	for shot_id in visible_shots:
		var start: PackedVector2Array = from_shots.get(shot_id, visible_shots[shot_id])
		var finish: PackedVector2Array = to_shots.get(shot_id, start)
		_remote_shots.append(_interpolate_shot(start, finish, blend))
	queue_redraw()


func _interpolate_shot(start: PackedVector2Array, finish: PackedVector2Array, blend: float) -> Vector2:
	# 前两项为位置和射手席位；后续是累计反弹点，只播放区间内新增的折线。
	if finish.size() <= start.size():
		return start[0].lerp(finish[0], blend)
	var path := finish.slice(start.size())
	path.append(finish[0])
	var point := start[0]
	var length := 0.0
	for corner in path:
		length += point.distance_to(corner)
		point = corner
	var remaining := length * blend
	point = start[0]
	for corner in path:
		var segment := point.distance_to(corner)
		if remaining <= segment:
			return point.move_toward(corner, remaining)
		remaining -= segment
		point = corner
	return point


func show_instant_hit(point: Vector2) -> void:
	var dot := Polygon2D.new()
	dot.color = Color("#292a26")
	dot.position = point
	var vertices := PackedVector2Array()
	for index in range(12):
		vertices.append(Vector2.from_angle(TAU * index / 12.0) * 3.0)
	dot.polygon = vertices
	add_child(dot)
	dot.create_tween().tween_callback(dot.queue_free).set_delay(0.04)


func _draw() -> void:
	for shot in _remote_shots:
		draw_circle(shot, 3.0, Color("#292a26"), true, -1.0, true)


func finish(tanks: PackedFloat32Array) -> void:
	_round_finished = true
	_snapshot_history.clear()
	_snapshot_history.append({"tick": _display_tick, "tanks": tanks, "shots": {}})
	_update_remote_presentation()
