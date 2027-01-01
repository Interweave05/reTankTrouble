extends RefCounted

const Bullet := preload("res://projectile/bullet.gd")
const Tank := preload("res://tank/tank.gd")
const RoundRules := preload("res://arena/round_rules.gd")
const DT := 0.06
const STEPS := 12
const HORIZON := STEPS * DT

# 分段记录弹心的起止时间和位置，反弹前后分开求交。
class Segment:
	var start: Vector2
	var end: Vector2
	var begin: float
	var finish: float
	var weight: float


var wall_cache: Dictionary = {}
var duel_target: Tank
var _tank: Tank
var _bounds: Rect2
var slices: Array[Array] = []


func _init(tank: Tank) -> void:
	_tank = tank
	var size: Vector2 = tank.get_node("CollisionShape2D").shape.size
	_bounds = Rect2(-size * 0.5, size).grow(Bullet.RADIUS)
	for index in range(STEPS):
		slices.append([])


func rebuild(tanks: Array, rules: RoundRules) -> void:
	for slice in slices:
		slice.clear()
	for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
		if shot.is_queued_for_deletion():
			continue
		var shooter := shot.get_shooter()
		if shooter != null and not _tank.get_parent().can_damage(shooter, _tank):
			continue
		var exempt: bool = shooter == _tank and shot.get_bounces_left() == GameSession.match_rules.bounces
		_trace(shot.global_position, shot.velocity, 0.0, minf(HORIZON, shot.get_remaining_life()),
			shot.get_bounces_left(), exempt, 1.0)
	for enemy: Tank in tanks:
		if enemy.health <= 0 or enemy.alliance == _tank.alliance:
			continue
		var ammo := rules.ammo_remaining(enemy)
		var free_slots := rules.free_projectile_slots(enemy)
		if ammo == 0 or free_slots == 0 or rules.protection_left > 0:
			continue
		var offset := _tank.global_position - enemy.global_position
		var turn := absf(enemy.global_transform.x.angle_to(offset)) / enemy.max_turn_speed
		var delay := maxf(turn, enemy.get_fire_cooldown())
		if delay >= HORIZON or offset.length() > (HORIZON - delay) * Bullet.SPEED + 90.0:
			continue
		var heading := offset.normalized()
		var muzzle: Vector2 = enemy.get_node("Muzzle").position
		var start := enemy.global_position + heading * muzzle.length()
		if not wall_hit(enemy.global_position, heading, muzzle.length()).is_empty():
			continue
		# 连射预测逐发衰减，避免把远期可能发射的子弹当成真实弹幕。
		# 单独推演反击的目标只保留少量预警权重，其他方向的威胁正常计分。
		var weight := 0.05 if enemy == duel_target else 0.19
		for index in range(3):
			if delay >= HORIZON or index == ammo or index == free_slots:
				break
			var limit := minf(HORIZON, delay + GameSession.match_rules.lifetime)
			_trace(start, heading * Bullet.SPEED, delay, limit, 0, false, weight)
			delay += enemy.fire_interval
			weight *= 0.5


func wall_hit(start: Vector2, heading: Vector2, distance: float) -> Dictionary:
	var end := start + heading * (distance + Bullet.RADIUS)
	var query := PhysicsRayQueryParameters2D.create(start, end, 1)
	var hit := _tank.get_world_2d().direct_space_state.intersect_ray(query)
	if hit.is_empty():
		return {}
	var normal: Vector2 = hit.normal
	var incidence := -heading.dot(normal)
	if incidence <= 0.001:
		return {}
	var travel := start.distance_to(hit.position) - Bullet.RADIUS / incidence
	if travel > distance:
		return {}
	hit.position = start + heading * maxf(0.0, travel)
	return hit


func _trace(start: Vector2, velocity: Vector2, time: float, limit: float,
		bounces: int, exempt: bool, weight: float) -> void:
	var speed := velocity.length()
	if speed <= 0.0 or start.distance_to(_tank.global_position) > (speed + _tank.max_speed) * limit + 45.0:
		return
	while time < limit:
		# 只共享静态墙面的射线结果。友伤、首段豁免与风险仍单车判断。
		var displacement := velocity * (limit - time)
		var key := Vector4(start.x, start.y, displacement.x, displacement.y)
		if not wall_cache.has(key):
			wall_cache[key] = wall_hit(start, velocity / speed, (limit - time) * speed)
		var hit: Dictionary = wall_cache[key]
		var finish := limit if hit.is_empty() else time + start.distance_to(hit.position) / speed
		if not exempt:
			var segment := Segment.new()
			segment.start = start
			segment.end = start + velocity * (finish - time)
			segment.begin = time
			segment.finish = finish
			segment.weight = weight
			for index in range(floori(time / DT), mini(STEPS, ceili(finish / DT))):
				slices[index].append(segment)
		if hit.is_empty() or bounces == 0:
			break
		exempt = false
		bounces -= 1
		time = finish
		start = hit.position + hit.normal * 0.05
		velocity = velocity.bounce(hit.normal)


# 只用真实弹道判断是否必须打断当前动作，预测中的敌方射击仍参与常规评分。
func imminent_hit(drive: Vector2) -> bool:
	var pose := _tank.global_transform
	for index in range(6):
		pose = pose.rotated_local(drive.y * _tank.max_turn_speed * DT)
		var motion := pose.x * drive.x * _tank.max_speed * DT
		if cost(index, pose, motion, true) > 0.0:
			return true
		pose.origin += motion
	return false


func cost(index: int, pose: Transform2D, motion: Vector2, actual_only := false) -> float:
	var risk := 0.0
	var time := index * DT
	for segment: Segment in slices[index]:
		if actual_only and segment.weight < 1.0:
			continue
		var begin := maxf(time, segment.begin)
		var finish := minf(time + DT, segment.finish)
		if finish <= begin:
			continue
		var velocity := (segment.end - segment.start) / (segment.finish - segment.begin)
		var relative := segment.start + velocity * (begin - segment.begin) - pose.origin
		relative -= motion * ((begin - time) / DT)
		var a := pose.basis_xform_inv(relative)
		var b := a + pose.basis_xform_inv((velocity - motion / DT) * (finish - begin))
		var distance := Geometry2D.get_closest_point_to_segment(Vector2.ZERO, a, b).length()
		if distance > 44.0:
			continue
		if actual_only:
			# 预留一帧转向与加速距离，擦边弹也允许提前解除动作锁定。
			if distance <= _bounds.size.length() * 0.5 + 5.0:
				return 1.0
			continue
		var fraction := _entry_fraction(a, b - a)
		var penalty := (44.0 - distance) * 0.85
		if fraction <= 1.0:
			var ttc := lerpf(begin, finish, fraction)
			penalty += 235.0 * (1.0 - 0.65 * ttc / HORIZON)
		risk += penalty * segment.weight
	return risk


# 分别求两个轴上进入与离开矩形的时间，取重叠区间。
func _entry_fraction(start: Vector2, motion: Vector2) -> float:
	var enter := 0.0
	var leave := 1.0
	for axis in range(2):
		if is_zero_approx(motion[axis]):
			if start[axis] < _bounds.position[axis] or start[axis] > _bounds.end[axis]:
				return INF
			continue
		var a := (_bounds.position[axis] - start[axis]) / motion[axis]
		var b := (_bounds.end[axis] - start[axis]) / motion[axis]
		enter = maxf(enter, minf(a, b))
		leave = minf(leave, maxf(a, b))
		if enter > leave:
			return INF
	return enter
