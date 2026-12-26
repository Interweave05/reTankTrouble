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
		var drift := _latest_tick - _display_tick - INTERPOLATION_TICKS
		var speed := clampf(1.0 + drift * 0.08, 0.9, 1.15)
		_display_tick = minf(_latest_tick, _display_tick + delta * Engine.physics_ticks_per_second * speed)
		_update_remote_presentation()


func can_control(slot: int) -> bool:
	if _round_finished or _snapshot_history.is_empty() or slot < 0 or slot >= _team_tanks.size():
		return false
	var latest: PackedFloat32Array = _snapshot_history.back()["tanks"]
	return latest[slot * 4 + 3] > 0


func step(delta: float, read_drive: Callable) -> void:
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
	GameSession.drive_player.rpc_id(1, GameSession.epoch, slot, _input_sequence, drive)
	GameSession.flush_gameplay()
	if _unconfirmed.size() >= ceili(DRIVE_TIMEOUT * Engine.physics_ticks_per_second):
		_unconfirmed.pop_front()
		_unconfirmed.append(drive)
		return
	_unconfirmed.append(drive)
	tank.set_drive(drive.x, drive.y)
	tank.move_drive(delta)


func apply_snapshot(tick: int, acknowledged: int, tanks: PackedFloat32Array, shots: Dictionary) -> void:
	if _round_finished or tick <= _latest_tick or tanks.size() != _team_tanks.size() * 4:
		return
	if _latest_tick < 0 or tick - _display_tick > SNAPSHOT_HISTORY_LIMIT:
		_display_tick = tick - INTERPOLATION_TICKS
	_latest_tick = tick
	while not _unconfirmed.is_empty() and _input_sequence - _unconfirmed.size() < acknowledged:
		_unconfirmed.pop_front()
	_needs_correction = true
	_snapshot_history.append({
		"tick": tick,
		"tanks": tanks,
		"shots": shots,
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
		var start: Vector4 = from_shots.get(shot_id, visible_shots[shot_id])
		var finish: Vector4 = to_shots.get(shot_id, start)
		_remote_shots.append(_interpolate_shot(start, finish, blend))
	queue_redraw()


func _interpolate_shot(start: Vector4, finish: Vector4, blend: float) -> Vector2:
	var a := Vector2(start.x, start.y)
	var b := Vector2(finish.x, finish.y)
	if start.z == finish.z and start.w == finish.w:
		return a.lerp(b, blend)
	# 最近一次反弹点在后续快照里持续携带，即使反弹当帧丢包也能恢复折线。
	var corner := Vector2(finish.z, finish.w)
	var incoming := a.distance_to(corner)
	var distance := (incoming + corner.distance_to(b)) * blend
	if distance < incoming:
		return a.move_toward(corner, distance)
	return corner.move_toward(b, distance - incoming)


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
