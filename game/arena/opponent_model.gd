extends RefCounted

const Tank := preload("res://tank/tank.gd")
const Bullet := preload("res://projectile/bullet.gd")
const SAMPLE := 0.1
const HISTORY := 40
const HIT_MARGIN := 13.0

# 前进、停车、倒退、左转、右转。只从已经发生的运动更新频率。
var _history: Array[int] = []
var _rotation: float
var _enemy: Tank
var _elapsed := 0.0
var _turn_rate := 0.0
var _last_speed := 0.0
var _reversal_rate := 0.0
var _prediction_frame := -1
var points := PackedVector2Array()
var weights := PackedFloat32Array()
var aim := Vector2.ZERO


func _init(enemy: Tank) -> void:
	_enemy = enemy
	_rotation = enemy.global_rotation


func observe(delta: float) -> void:
	_elapsed += delta
	if _elapsed < SAMPLE:
		return
	_elapsed -= SAMPLE
	var turn := angle_difference(_rotation, _enemy.global_rotation)
	_rotation = _enemy.global_rotation
	var speed := _enemy.get_actual_velocity().dot(_enemy.global_transform.x)
	_turn_rate = lerpf(_turn_rate, turn / SAMPLE, 0.5)
	_reversal_rate *= 0.85
	if absf(speed) > 12.0:
		if speed * _last_speed < 0.0:
			_reversal_rate = minf(1.0, _reversal_rate + 0.35)
		_last_speed = speed
	var action := 1
	if absf(speed) > 12.0:
		action = 0 if speed > 0 else 2
		if absf(turn) > 0.08:
			action = 3 if turn < 0 else 4
	_history.append(action)
	if _history.size() > HISTORY:
		_history.pop_front()


func predict(origin: Vector2, muzzle: float) -> void:
	var frame := Engine.get_physics_frames()
	if frame == _prediction_frame:
		return
	_prediction_frame = frame
	var position := _enemy.global_position
	var velocity := _enemy.get_actual_velocity()
	var flight := clampf((origin.distance_to(position) - muzzle) / Bullet.SPEED, 0.0, 0.85)
	flight = clampf((origin.distance_to(position + velocity * flight) - muzzle) / Bullet.SPEED, 0.0, 0.85)
	var forward := _enemy.global_transform.x * _enemy.max_speed
	var moving := velocity if velocity.length() > 12.0 else forward
	# 用近期实测转速外推弧线，频繁掉头时缩短提前量并增加反向分支权重。
	var reversal := _reversal_rate * clampf(flight / 0.35, 0.0, 1.0)
	var half_turn := _turn_rate * flight * 0.5
	var lead := velocity.rotated(half_turn) * (1.0 - 0.7 * reversal)
	if absf(half_turn) > 0.001:
		lead *= sin(half_turn) / half_turn
	var angle := flight * _enemy.max_turn_speed * 0.5
	var branches := [forward, Vector2.ZERO, -forward, moving.rotated(-angle), moving.rotated(angle)]
	points.clear()
	weights.clear()
	var hit := KinematicCollision2D.new()
	for index in range(branches.size() + 1):
		var motion: Vector2 = lead if index == 0 else branches[index - 1]
		motion *= flight
		if not motion.is_zero_approx() and _enemy.test_move(_enemy.global_transform, motion, hit):
			motion = hit.get_travel()
		points.append(position + motion)
		var weight := 0.56 if index == 0 else 0.44 * (1 + _history.count(index - 1)) / (5 + _history.size())
		if index == 0:
			weight -= 0.2 * reversal
		elif index == (3 if _last_speed > 0.0 else 1):
			weight += 0.2 * reversal
		weights.append(weight)
	aim = points[0]
	var best := -INF
	for point in points:
		var score := chance(origin, origin.direction_to(point))
		if score > best:
			best = score
			aim = point


func chance(origin: Vector2, heading: Vector2) -> float:
	var probability := 0.0
	for index in range(points.size()):
		var offset := points[index] - origin
		if offset.dot(heading) > 0.0 and absf(offset.cross(heading)) < HIT_MARGIN:
			probability += weights[index]
	return probability


# 余弹紧张时，对手即使立即倒车或转弯，弹道还能覆盖多少车身。
func close_shot_chance(origin: Vector2, heading: Vector2, muzzle: float) -> float:
	var offset := _enemy.global_position - origin
	var along := offset.dot(heading)
	if along <= 0.0:
		return 0.0
	var facing := _enemy.global_transform.x
	var retreat := _enemy.max_speed * absf(facing.dot(heading))
	# 车体半宽 12 加弹半径 3，在横向偏离 13 时，约提前 8 像素接触。
	var flight := maxf(0.0, along - muzzle - 8.0) / maxf(1.0, Bullet.SPEED - retreat)
	flight += 1.0 / Engine.physics_ticks_per_second
	# 横向分量最多以转速线性增长，积分得到飞行期间可横移的距离。
	var lateral := minf(1.0, absf(facing.cross(heading)) + 0.5 * _enemy.max_turn_speed * flight)
	var error := absf(offset.cross(heading)) + _enemy.max_speed * flight * lateral
	return clampf(1.0 - (error - HIT_MARGIN) / 12.0, 0.0, 1.0)


# 除了命中率，比较新弹道能额外封住多少可达出口，重叠火力只计一次。
func denial(origin: Vector2, heading: Vector2, existing: Array) -> float:
	var covered := 0
	var reachable := 0
	for point in points:
		if point.distance_to(_enemy.global_position) < 18.0:
			continue
		reachable += 1
		var offset := point - origin
		if offset.dot(heading) <= 0.0 or absf(offset.cross(heading)) > 23.0:
			continue
		var blocked := false
		for shot in existing:
			var travel: Vector2 = point - shot.global_position
			var direction: Vector2 = shot.velocity.normalized()
			if direction.dot(travel) > 0.0 and absf(direction.cross(travel)) < 20.0:
				blocked = true
				break
		if not blocked:
			covered += 1
	return float(covered) / maxi(1, reachable)
