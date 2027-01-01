extends "res://arena/opponent_model.gd"

const Danger := preload("res://arena/nightmare_danger.gd")
const STEP := Danger.DT * 2.0
const STEPS := Danger.STEPS
const REPLIES := [
	Vector2.ZERO, Vector2.RIGHT, Vector2.LEFT,
	Vector2(1, -1), Vector2(1, 1), Vector2(-1, -1), Vector2(-1, 1),
]

class Reply:
	var poses: Array[Transform2D] = []
	var covered := false

var replies: Array[Reply] = []
var _danger: Danger
var _memory: Dictionary
var _action := 0
var _under_fire := false
var _age := INF
var _can_suppress := false


func _init(enemy: Tank, danger: Danger, memory: Dictionary) -> void:
	super(enemy)
	_danger = danger
	_memory = memory
	for _drive in REPLIES:
		replies.append(Reply.new())


# 以受威胁前的动作作为条件，下一次采样时才记录真实反应。
func observe(delta: float) -> void:
	_age += delta
	_elapsed += delta
	if _elapsed < SAMPLE:
		return
	_elapsed -= SAMPLE
	var speed := _enemy.get_actual_velocity().dot(_enemy.global_transform.x)
	var turn := angle_difference(_rotation, _enemy.global_rotation)
	_rotation = _enemy.global_rotation
	var action := 0
	if absf(speed) > 12.0:
		action = 1 if speed > 0.0 else 2
		if absf(turn) > 0.08:
			action = (3 if speed > 0.0 else 5) + int(turn > 0.0)
	var counts := _counts(_under_fire)
	for index in range(counts.size()):
		counts[index] *= 0.95
	counts[action] += 1.0
	_action = action
	_under_fire = false
	for shot: Bullet in _enemy.get_tree().get_nodes_in_group("projectiles"):
		var shooter := shot.get_shooter() as Tank
		if shot.is_queued_for_deletion() or shooter == null or shooter.alliance == _enemy.alliance:
			continue
		var offset := _enemy.global_position - shot.global_position
		var heading := shot.velocity.normalized()
		var distance := offset.dot(heading)
		if distance <= 0.0 or distance > Bullet.SPEED * minf(0.55, shot.get_remaining_life()):
			continue
		if absf(offset.cross(heading)) < 40.0 and _danger.wall_hit(shot.global_position, heading, distance).is_empty():
			_under_fire = true
			break


func _counts(threatened: bool) -> PackedFloat32Array:
	var key := Vector2i(_action, int(threatened))
	if not _memory.has(key):
		var counts := PackedFloat32Array()
		counts.resize(REPLIES.size())
		_memory[key] = counts
	return _memory[key]


func predict(origin: Vector2, muzzle: float) -> void:
	if _age < 0.05:
		return
	_age = 0.0
	var counts := _counts(_under_fire)
	var reactions := _counts(true)
	points.clear()
	weights.clear()
	var total := 0.0
	for index in range(REPLIES.size()):
		var reply := replies[index]
		_rollout(reply, REPLIES[index])
		points.append(_intercept(reply, origin, muzzle))
		# 新对手以惯性为先验，实战逐渐加大对其受压反应的权重。
		var weight := 0.5 + counts[index] + reactions[index] * 1.5
		if index == _action:
			weight += 3.0
		weights.append(weight)
		total += weight
	for index in range(weights.size()):
		weights[index] /= total
	if _can_suppress:
		# 只考虑下一发抵达前的封锁，避免把远期反弹当作当前已被封住的路线。
		var travel := (origin.distance_to(_enemy.global_position) - muzzle) / (Bullet.SPEED - _enemy.max_speed)
		var horizon := clampf(travel + STEP, STEP, STEP * STEPS)
		for shot: Bullet in _enemy.get_tree().get_nodes_in_group("projectiles"):
			var shooter := shot.get_shooter() as Tank
			if not shot.is_queued_for_deletion() and shooter != null and shooter.alliance != _enemy.alliance:
				_mark_covered(shot, horizon)
	aim = _enemy.global_position
	var best := -INF
	for point in points:
		var heading := origin.direction_to(point)
		var score := chance(origin, heading)
		if _can_suppress:
			# 有未封锁的路线时优先补射，所有分支都有弹丸覆盖时再按命中率选择。
			var gain := _new_coverage(origin, heading)
			score = gain if gain > 0.0 else score - 1.0
		if score > best and _danger.wall_hit(origin, heading, origin.distance_to(point)).is_empty():
			best = score
			aim = point


func set_suppression(enabled: bool) -> void:
	if _can_suppress != enabled:
		_can_suppress = enabled
		_age = INF


static func advance(tank: Tank, pose: Transform2D, drive: Vector2, dt: float, hit: KinematicCollision2D) -> Transform2D:
	if drive.y != 0.0:
		var turn := pose.rotated_local(drive.y * tank.max_turn_speed * dt)
		if not tank.test_move(turn, Vector2.ZERO, hit, 0.08, true):
			pose = turn
	var motion := pose.x * drive.x * tank.max_speed * dt
	if drive.x != 0.0 and tank.test_move(pose, motion, hit):
		motion = hit.get_travel()
	pose.origin += motion
	return pose


func _rollout(reply: Reply, drive: Vector2) -> void:
	reply.poses.clear()
	reply.covered = false
	var pose := _enemy.global_transform
	reply.poses.append(pose)
	var hit := KinematicCollision2D.new()
	for step in range(STEPS):
		pose = advance(_enemy, pose, drive, STEP, hit)
		reply.poses.append(pose)


func _intercept(reply: Reply, origin: Vector2, muzzle: float) -> Vector2:
	var previous := origin.distance_to(reply.poses[0].origin) - muzzle
	if previous <= 0.0:
		return reply.poses[0].origin
	for step in range(1, STEPS + 1):
		var point := reply.poses[step].origin
		var gap := origin.distance_to(point) - muzzle - Bullet.SPEED * step * STEP
		if gap <= 0.0:
			return reply.poses[step - 1].origin.lerp(point, previous / (previous - gap))
		previous = gap
	return reply.poses.back().origin


# 同一时间段内用弹丸和车体的相对运动求交，墙面反弹处拆成两段。
func _mark_covered(shot: Bullet, horizon: float) -> void:
	var start := shot.global_position
	var heading := shot.velocity.normalized()
	var elapsed := 0.0
	var limit := minf(shot.get_remaining_life(), horizon)
	if start.distance_to(_enemy.global_position) > (Bullet.SPEED + _enemy.max_speed) * limit + HIT_MARGIN:
		return
	for bounce in range(shot.get_bounces_left() + 1):
		if elapsed >= limit:
			break
		var hit := _danger.wall_hit(start, heading, (limit - elapsed) * Bullet.SPEED)
		var end := limit if hit.is_empty() else elapsed + start.distance_to(hit.position) / Bullet.SPEED
		for step in range(floori(elapsed / STEP), mini(STEPS, ceili(end / STEP))):
			var t0 := maxf(elapsed, step * STEP)
			var t1 := minf(end, (step + 1) * STEP)
			var p0 := start + heading * Bullet.SPEED * (t0 - elapsed)
			var p1 := start + heading * Bullet.SPEED * (t1 - elapsed)
			if p0.distance_to(_enemy.global_position) > _enemy.max_speed * t1 + Bullet.SPEED * STEP + HIT_MARGIN:
				continue
			for reply in replies:
				if reply.covered:
					continue
				var a := reply.poses[step].origin
				var b := reply.poses[step + 1].origin
				var from := p0 - a.lerp(b, t0 / STEP - step)
				var to := p1 - a.lerp(b, t1 / STEP - step)
				reply.covered = Geometry2D.get_closest_point_to_segment(Vector2.ZERO, from, to).length() < HIT_MARGIN
		if hit.is_empty():
			break
		elapsed = end
		start = hit.position + hit.normal * 0.05
		heading = heading.bounce(hit.normal)


func _new_coverage(origin: Vector2, heading: Vector2) -> float:
	var gain := 0.0
	for index in range(replies.size()):
		if replies[index].covered:
			continue
		var offset := points[index] - origin
		if offset.dot(heading) > 0.0 and absf(offset.cross(heading)) < HIT_MARGIN:
			gain += weights[index]
	return gain


func denial(origin: Vector2, heading: Vector2, _existing: Array) -> float:
	return _new_coverage(origin, heading) if _can_suppress else 0.0
