extends "res://arena/tank_ai.gd"

const Danger := preload("res://arena/nightmare_danger.gd")
const Model := preload("res://arena/opponent_model.gd")
const BANK_RANGE := 680.0
const Search := preload("res://arena/nightmare_search.gd")

# 同场 AI 共享物理帧预算；只限制额外搜索，基础动作与紧急避弹始终保留。
class FrameBudget:
	var frame := -1
	var deadline := 0
	var wall_cache := {}
	var count := 0

	func begin() -> void:
		var current := Engine.get_physics_frames()
		if frame != current:
			frame = current
			wall_cache.clear()
			deadline = Time.get_ticks_usec() + roundi(250000.0 / Engine.physics_ticks_per_second)


var _budget: FrameBudget
var _deferred_frames := 0
var _warmup := 0
var _search := Search.new()
var weights := Search.load_weights()
var _danger: Danger
var _models: Dictionary[Tank, Model] = {}
var _model: Model
var _plans: Dictionary
var _friends: Array[Tank] = []
var _check := 0.0
var _control := Vector2.ZERO
var _requested := false
var _permit := false
var _visible := false
var _goal := Vector2.ZERO
var _cover := Vector2.INF
var _peek := Vector2.INF
var _peek_time := 0.0
var _withdraw := false
var _bank_heading := Vector2.ZERO
var _scan_left := 0.0
var _bank_count := 0
var _risk_weight := 1.0
var _pressure := 0.0
var _chance := 0.0
var _denial := 0.0


func _init(tank: Tank, maze: Maze, routes: AStar2D, mode: int, plans: Dictionary, budget: FrameBudget = FrameBudget.new()) -> void:
	super(tank, maze, routes, mode)
	_aim_gain = 22.0
	_danger = Danger.new(tank)
	_plans = plans
	_budget = budget
	_danger.wall_cache = budget.wall_cache
	_warmup = budget.count
	_scan_left = _warmup * 0.035
	budget.count += 1


func step(delta: float, tanks: Array) -> void:
	if _tank.health <= 0:
		return
	_budget.begin()
	_check -= delta
	_search.elapsed += delta
	_scan_left -= delta
	_peek_time -= delta
	_friends.clear()
	for other: Tank in tanks:
		if other == _tank or other.health <= 0:
			continue
		if other.alliance == _tank.alliance:
			_friends.append(other)
			continue
		if not _models.has(other):
			_models[other] = Model.new(other)
		_models[other].observe(delta)

	# 基类提供本帧可行的射击与寻路建议，最终动作由滚动规划选定。
	var previous := _target
	var progress_health := _progress_target_health
	_requested = false
	super.step(delta, tanks)
	if _target == null:
		return
	if previous != _target or _target.health < progress_health:
		_pressure = 0.0
	elif _visible:
		_pressure = minf(1.0, _pressure + delta / 4.0)
	if previous != _target:
		_search.reset()
		_check = 0.0
		_cover = Vector2.INF
		_peek = Vector2.INF
		_withdraw = false
		_peek_time = 0.0
	_model = _models[_target]
	var suggested := _tank.get_drive_command()
	if _warmup > 0:
		_warmup -= 1
		_control = suggested
		if not _requested:
			return
	var urgent := _requested or _tank.global_position.distance_squared_to(_target.global_position) < 220.0 * 220.0
	if not urgent and (_check > 0.05 or _check <= 0.00001):
		for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
			if shot.global_position.distance_squared_to(_tank.global_position) < 180.0 * 180.0:
				urgent = true
				break
	if _check <= 0.00001 or (urgent and _check > 0.05) or (_requested and not _permit):
		if not urgent and _budget.count > 1 and Time.get_ticks_usec() >= _budget.deadline and _deferred_frames < 2:
			_deferred_frames += 1
			return
		_deferred_frames = 0
		_decide(tanks, suggested)
		_check = 0.05 if urgent or _visible or _budget.count == 1 else 0.1
	var drive := _control
	if _escape_left > 0.0:
		drive = suggested
	elif absf(drive.y - suggested.y) < 0.2:
		drive.y = suggested.y
	_tank.set_drive(drive.x, drive.y)
	if _requested and _permit and _friendly_clear():
		super._fire()
		_check = 0.0


func _fire() -> void:
	_requested = true


func _avoid_shots(_delta: float, _tanks: Array) -> bool:
	# 预测来弹和主动进攻在 _decide 中一起评分。
	return false


func _aim_offset() -> Vector2:
	if _models.has(_target):
		var model := _models[_target]
		if not model.points.is_empty() and _clear_flight(_tank.global_position, model.aim):
			return model.aim - _tank.global_position
	return super._aim_offset()


func _team_bias(enemy: Tank) -> float:
	for friend in _friends:
		if _plans.has(friend) and _plans[friend].target == enemy:
			return -145.0 if enemy.health == 1 else 50.0
	return 0.0


func _position_bias(point: Vector2) -> float:
	var cost := 0.0
	for friend in _friends:
		if not _plans.has(friend):
			continue
		var plan: Dictionary = _plans[friend]
		if point.distance_to(plan.goal) < 70.0:
			cost += 180.0
		if plan.target == _target:
			var approach := _target.global_position.direction_to(point)
			cost += 95.0 * approach.dot(_target.global_position.direction_to(plan.goal))
	return cost


func _friendly_clear() -> bool:
	for friend in _friends:
		var offset := friend.global_position - _tank.global_position
		var travel := offset.dot(_tank.global_transform.x)
		if travel <= 0 or travel > _tank.global_position.distance_to(_target.global_position):
			continue
		var future := offset + friend.get_actual_velocity() * minf(0.5, travel / Bullet.SPEED)
		if absf(future.cross(_tank.global_transform.x)) < 22.0:
			return false
	return true


func _decide(tanks: Array, suggested: Vector2) -> void:
	var origin := _tank.global_position
	_model.predict(origin, _muzzle_distance)
	_visible = _has_clear_shot(_target.global_position)
	_risk_weight = clampf(1.0 + 0.23 * (_target.health - _tank.health), 0.65, 1.6)
	if _tank.health == 1:
		_risk_weight += 0.4
	_goal = origin + _tank.global_transform.x * suggested.x * 80.0
	if _visible:
		_bank_heading = Vector2.ZERO
	if _waypoint < _path.size() and (not _visible or _flank_left > 0.0):
		_goal = _path[_waypoint]
	elif _visible:
		var gap := lerpf(155.0, 74.0, _pressure) * _risk_weight * float(weights.spacing)
		_goal = _target.global_position + _target.global_position.direction_to(origin) * gap
	_update_cover(origin)
	_danger.rebuild(tanks)
	var heading := _tank.global_transform.x
	_chance = _model.chance(origin, heading) if _visible else 0.0
	_denial = 0.0
	if _visible and _shot_wait <= 0.0:
		var allied_shots := []
		for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
			var shooter := shot.get_shooter() as Tank
			if shooter != null and shooter.alliance == _tank.alliance:
				allied_shots.append(shot)
		_denial = _model.denial(origin, heading, allied_shots)
		if not _requested and _denial >= 0.5 and _chance >= 0.12 and _tank.health > 1:
			_requested = _clear_flight(origin, origin + heading * origin.distance_to(_target.global_position))
	var deadline := 0
	if _budget.count > 1:
		var share := roundi(250000.0 / Engine.physics_ticks_per_second / _budget.count)
		deadline = mini(_budget.deadline, Time.get_ticks_usec() + share)
	_control = _search.choose(suggested, _rng, _score_plan.bind(suggested), deadline)
	_permit = _search.fire
	_plans[_tank] = {"target": _target, "goal": _goal, "heading": heading, "firing": _requested and _permit}


# 记住出墙角前最后一个有掩护的位置，探头后根据敌方冷却决定撤回或抢枪。
func _update_cover(origin: Vector2) -> void:
	if _peek != Vector2.INF:
		if _peek_time <= 0.0:
			_peek = Vector2.INF
			_cover = Vector2.INF
			_withdraw = false
			_peek_time = 0.6
			return
		if _target.get_fire_cooldown() > 0.0 or origin.distance_to(_cover) < 8.0:
			_withdraw = false
		_goal = _cover if _withdraw else _peek
		return
	if _peek_time > 0.0:
		return
	if not _visible:
		if origin.distance_to(_target.global_position) < 380.0 and not _clear_flight(origin, _target.global_position):
			_cover = origin
		return
	if _cover == Vector2.INF or origin.distance_to(_cover) > 55.0:
		_cover = Vector2.INF
		return
	if _target.get_fire_cooldown() > 0.05 or _requested:
		return
	var direction := _cover.direction_to(origin)
	if absf(direction.dot(_tank.global_transform.x)) < 0.68:
		return
	var retreat := _cover - direction * 22.0
	if not _maze.can_drive_between(origin, retreat) or _clear_flight(retreat, _target.global_position):
		return
	_cover = retreat
	_peek = origin + direction * 9.0
	_withdraw = true
	_peek_time = 0.52
	_goal = retreat


func _score_plan(sequence: PackedVector2Array, suggested: Vector2) -> Vector2:
	var first := sequence[0]
	var pose := _tank.global_transform
	var contact := KinematicCollision2D.new()
	var score := -first.distance_to(_control) * 2.0 - first.distance_to(suggested) * 5.0
	var future_shot := 0.0
	var after_reload := 0.0
	var reward := (108.0 if _target.health == 1 else 65.0) * float(weights.attack)
	var aim := _model.aim if _visible else _goal
	if _flank_left > 0.0 and not _requested:
		aim = _goal
	if not _visible and _bank_heading != Vector2.ZERO:
		aim = pose.origin + _bank_heading * 300.0
	for index in range(Danger.STEPS):
		var drive := sequence[index]
		var turned := pose.rotated_local(drive.y * _tank.max_turn_speed * Danger.DT)
		if drive.y != 0.0 and _tank.test_move(turned, Vector2.ZERO, contact, 0.08, true):
			score -= 4.0
		else:
			pose = turned
		var motion := pose.x * drive.x * _tank.max_speed * Danger.DT
		if drive.x != 0.0 and _tank.test_move(pose, motion, contact):
			motion = contact.get_travel()
			score -= 8.0
		score -= float(weights.danger) * _risk_weight * _danger.cost(index, pose, motion)
		pose.origin += motion
		var time := (index + 1) * Danger.DT
		var offset := aim - pose.origin
		var angle := absf(pose.x.angle_to(offset))
		score -= float(weights.aim) * angle * (2.4 if _visible else 1.2)
		if _visible and time >= _shot_wait and angle < 0.24:
			var accuracy := clampf(1.0 - absf(pose.x.cross(offset)) / 32.0, 0.0, 1.0)
			var value := accuracy * reward * (1.0 - time * 0.7)
			future_shot = maxf(future_shot, value)
			if time >= _tank.fire_interval:
				after_reload = maxf(after_reload, value)
		if index == 3 or index == Danger.STEPS - 1:
			var gain := _tank.global_position.distance_to(_goal) - pose.origin.distance_to(_goal)
			score += float(weights.progress) * gain * (1.2 if _peek != Vector2.INF else 0.32)
			for friend in _friends:
				var relative := pose.origin - friend.global_position
				if (relative - friend.get_actual_velocity() * time).length() < 54.0:
					score -= 32.0
				if not _plans.has(friend):
					continue
				var plan: Dictionary = _plans[friend]
				var line: Vector2 = plan.heading
				if plan.firing and relative.dot(line) > 0 and absf(relative.cross(line)) < 26.0:
					score -= 90.0
	# 对比现在开炮后等冷却与保留下一次更好射击机会的收益。
	var now := -INF
	if _requested:
		var chance := _chance if _visible else 0.82
		now = reward * chance + 18.0 * _denial + after_reload * 0.55
	return Vector2(score + maxf(now, future_shot), 1.0 if now >= future_shot else 0.0)


# 360° 粗扫；反射一次后角度误差符号翻转，两次后恢复。
func _try_bank_shot() -> bool:
	if _bank_target == null and _scan_left > 0.0:
		return false
	if _bank_target != _target or _scan_left <= 0.0:
		_scan_left = 0.2
		_bank_target = _target
		_bank_heading = Vector2.ZERO
		var best := INF
		var samples := 180
		if _budget.count > 1:
			var remaining := _budget.deadline - Time.get_ticks_usec()
			if remaining <= 0:
				_scan_left = 0.05
				return false
			samples = 60 if remaining < 1000 else 120
		for index in range(samples):
			var heading := Vector2.from_angle(index * TAU / samples)
			var start := _tank.global_position
			var direction := heading
			var distance := 0.0
			for bounce in range(1, mini(2, GameSession.match_rules.bounces) + 1):
				var hit := _danger.wall_hit(start, direction, BANK_RANGE - distance)
				if hit.is_empty() or start.distance_to(hit.position) < 28.0:
					break
				distance += start.distance_to(hit.position)
				direction = direction.bounce(hit.normal)
				start = hit.position + hit.normal * 0.5
				var offset := _target.global_position - start
				var total := distance + offset.length()
				if total > BANK_RANGE + 100.0 or offset.dot(direction) <= 0.0:
					continue
				offset = _predict_target(total) - start
				var miss := direction.cross(offset)
				if absf(miss) > 22.0:
					continue
				var correction := miss / maxf(total, 1.0)
				var refined := heading.rotated(-correction if bounce == 1 else correction)
				var turn := absf(_tank.global_transform.x.angle_to(refined))
				var cost := total + turn * 175.0 + bounce * 38.0
				if cost < best and _bank_hit(refined, bounce):
					best = cost
					_bank_heading = refined
					_bank_count = bounce
	if _bank_heading == Vector2.ZERO:
		return false
	var error := _tank.global_transform.x.angle_to(_bank_heading)
	_tank.set_drive(0.0, error * _aim_gain)
	if absf(error) < 0.018 and _shot_wait <= 0.0:
		if _bank_hit(_tank.global_transform.x, _bank_count):
			_fire()
		elif absf(error) < 0.002:
			_bank_heading = Vector2.ZERO
			return false
	return true


func _bank_hit(heading: Vector2, count: int) -> bool:
	var origin := _tank.global_position
	var start := origin
	var distance := 0.0
	for bounce in range(count):
		var hit := _danger.wall_hit(start, heading, BANK_RANGE - distance)
		if hit.is_empty() or -heading.dot(hit.normal) < 0.2:
			return false
		var impact: Vector2 = hit.position
		if start.distance_to(impact) < 28.0 or not _clear_flight(start, impact - heading * 0.5):
			return false
		if bounce > 0 and Geometry2D.get_closest_point_to_segment(origin, start, impact).distance_to(origin) < 26.0:
			return false
		distance += start.distance_to(impact)
		heading = heading.bounce(hit.normal)
		start = impact + hit.normal * 0.5
	var prediction := _predict_target(distance + start.distance_to(_target.global_position))
	var offset := prediction - start
	if distance + offset.length() > minf(BANK_RANGE, Bullet.SPEED * GameSession.match_rules.lifetime) or offset.dot(heading) <= 0.0 or absf(offset.cross(heading)) > 10.0:
		return false
	return _bank_exit_clear(start, start + heading * offset.length())
