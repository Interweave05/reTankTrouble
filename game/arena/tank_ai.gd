extends RefCounted

const DODGE_STEPS := 12
const AIM_TOLERANCE := 0.12
const TARGET_REFRESH := 0.4
const SHOT_INTERVAL := 0.62
const SHOT_RANGE := 550.0
const PROGRESS_DISTANCE := 32.0
const PROGRESS_WINDOW := 3.0
const REPOSITION_REACHED := 14.0
const Bullet := preload("res://projectile/bullet.gd")
const Tank := preload("res://tank/tank.gd")
const Maze := preload("res://arena/maze.gd")
const Roster := preload("res://arena/local_roster.gd")
const MatchSettings := preload("res://arena/match_settings.gd")
const RoundRules := preload("res://arena/round_rules.gd")

var _easy := false
var _hard := false
var _crazy := false
var _nightmare := false
var _aim_gain := 3.0
var _tactical := false
var _dodge_check := 0.0
var _dodge_interval := 0.13
var _dodge := Vector2.INF
var _bank_check := 0.0
var _bank_point := Vector2.INF
var _bank_normal := Vector2.ZERO
var _bank_target: Tank
var _bank_until := 0.0

var _tank: Tank
var _drive := Vector2.ZERO
var _recovering := false
var _maze: Maze
var _routes: AStar2D
var _rules: RoundRules
var _target: Tank
var _path := PackedVector2Array()
var _waypoint := 0
var _refresh_left := 0.0
var _shot_wait := SHOT_INTERVAL
var _shot_shape := CircleShape2D.new()
var _progress_target: CharacterBody2D
var _progress_target_health := 0
var _progress_target_distance := INF
var _best_target_distance := INF
var _progress_left := PROGRESS_WINDOW
var _reposition := Vector2.INF
var _flank_left := 0.0
var _last_position := Vector2.ZERO
var _last_rotation := 0.0
var _muzzle_distance := 0.0
var _blocked_time := 0.0
var _escape_left := 0.0
var _escape_direction := 0.0
var _rng := RandomNumberGenerator.new()


func _init(tank: Tank, maze: Maze, routes: AStar2D, mode: int, rules: RoundRules) -> void:
	_tank = tank
	_maze = maze
	_routes = routes
	_rules = rules
	_easy = mode == Roster.ControlMode.AI_EASY
	_nightmare = mode == Roster.ControlMode.AI_NIGHTMARE or mode == Roster.ControlMode.AI_HELL
	_crazy = mode == Roster.ControlMode.AI_CRAZY or _nightmare
	_hard = _crazy or mode == Roster.ControlMode.AI_HARD
	if _hard:
		_dodge_interval = 0.065
	if _crazy:
		_aim_gain = 7.0 if _nightmare else 4.0
		_dodge_interval = 0.035 if _nightmare else 0.065
		_shot_wait = 0.0 if _nightmare else SHOT_INTERVAL
	_tactical = not _easy and not GameSession.local_rl_training
	if GameSession.local_rl_training:
		_rng.seed = GameSession.maze_seed ^ hash(str(tank.get_path()))
	else:
		_rng.randomize()
	_shot_shape.radius = Bullet.RADIUS
	_last_position = tank.global_position
	_last_rotation = tank.global_rotation
	_muzzle_distance = tank.get_node("Muzzle").position.length()
	_reset_progress()


func step(delta: float, opponents: Array) -> void:
	if _tank.health <= 0:
		return
	_drive = Vector2.ZERO
	_recovering = false
	_think(delta, opponents)
	_tank.set_drive(_drive.x, _drive.y)


func _think(delta: float, opponents: Array) -> void:
	_bank_check -= delta
	_bank_until -= delta
	_flank_left -= delta
	_shot_wait = MatchSettings.tick_timer(_shot_wait, delta)
	# 也覆盖中途接管空弹车辆的情形。下一局会重新创建 AI。
	if _rules.ammo_remaining(_tank) == 0:
		_shot_wait = INF
	_refresh_left -= delta
	if _target == null or _target.get("health") == 0:
		_reposition = Vector2.INF
		_plan_route(opponents)
	elif _refresh_left <= 0.0 and (_reposition == Vector2.INF or _crazy):
		_reposition = Vector2.INF
		_plan_route(opponents)
	if _target == null:
		return

	var origin := _tank.global_position
	_recovering = _recover_if_blocked(delta)
	if _recovering:
		_dodge_check = 0.0
		return
	if _tactical and _avoid_shots(delta, opponents):
		# 困难及以上可以在闪避来弹的同时抓住直射窗口；普通 AI 仍专注躲避。
		if _hard and _shot_wait == 0.0 and _has_clear_shot(_target.global_position):
			_try_direct_shot(_aim_offset())
			# 闪避会暂时冻结瞄准转向；预测点不共线时仍复核当前车身，
			# 避免高档 AI 在有射击窗口时因提前量而整段停火。
			if _shot_wait == 0.0:
				_try_direct_shot(_target.global_position - origin)
			if _shot_wait == 0.0:
				var dodge_aim := _aim_offset()
				var dodge_error := wrapf(dodge_aim.angle() - _tank.global_rotation, -PI, PI)
				_drive.y = clampf(dodge_error * _aim_gain, -1.0, 1.0)
		return
	_watch_progress(delta)
	var visible := _has_clear_shot(_target.global_position)
	if _hard and GameSession.match_rules.bounces > 0 and not visible and _shot_wait <= 0.2 and _try_bank_shot():
		return
	if _reposition != Vector2.INF and (not visible or _flank_left > 0.0):
		if visible and _shot_wait == 0.0:
			_try_direct_shot(_aim_offset())
		_follow_path()
		if origin.distance_to(_reposition) < REPOSITION_REACHED:
			_reposition = Vector2.INF
			_reset_progress()
			_plan_route(opponents)
		return

	if visible:
		if _reposition != Vector2.INF:
			_reposition = Vector2.INF
			_refresh_left = 0.0
		var offset := _target.global_position - origin if _easy else _aim_offset()
		var aim_error := wrapf(offset.angle() - _tank.global_rotation, -PI, PI)
		var throttle := 0.0
		if _tactical:
			throttle = _combat_throttle(aim_error)
		elif absf(aim_error) < 0.35 and offset.length() > 130.0 and _maze.can_drive_between(origin, _target.global_position):
			throttle = 0.72
		_drive = Vector2(throttle, aim_error * _aim_gain)
		if absf(aim_error) <= AIM_TOLERANCE and _shot_wait == 0.0:
			_try_direct_shot(offset)
		return

	_follow_path()


func _try_direct_shot(offset: Vector2) -> void:
	var origin := _tank.global_position
	var heading := _tank.global_transform.x.normalized()
	if heading.dot(offset) <= 0.0 or absf(heading.cross(offset)) > 11.0:
		return
	if _clear_flight(origin, origin + heading * offset.length()):
		_fire()


func _fire() -> void:
	if _tank.get_parent().request_tank_fire(_tank):
		_shot_wait = 0.95 if _easy else SHOT_INTERVAL
		_shot_wait = _tank.get_fire_cooldown() if _nightmare else maxf(_shot_wait, _tank.get_fire_cooldown())


func _combat_throttle(error: float) -> float:
	if absf(error) > 0.55:
		return 0.0
	var origin := _tank.global_position
	var distance := origin.distance_to(_target.global_position)
	var throttle := 0.0
	if distance < 105.0 or (_hard and distance < 185.0 and _shot_wait > 0.28):
		throttle = -0.85
	elif distance > 210.0 or (_hard and distance > 145.0 and _shot_wait < 0.15):
		throttle = 0.75
	return _clear_throttle(throttle)


func _clear_throttle(throttle: float) -> float:
	var origin := _tank.global_position
	if throttle != 0.0 and _maze.can_drive_between(origin, origin + _tank.global_transform.x * throttle * 52.0):
		return throttle
	return 0.0


func _avoid_shots(delta: float, tanks: Array) -> bool:
	_dodge_check -= delta
	if _dodge_check <= 0.0:
		_dodge_check = _dodge_interval
		_dodge = _choose_dodge(tanks)
	if _dodge == Vector2.INF:
		return false
	_drive = _dodge
	_refresh_left = minf(_refresh_left, 0.12)
	_reposition = Vector2.INF
	_flank_left = 0.0
	return true


# 只读扫掠弹丸的实际碰撞形状，每个采样点对应同一时刻的候选车位。
func _predict_flight(shot: Bullet, dt: float) -> PackedVector2Array:
	var path := PackedVector2Array()
	var pose := shot.global_transform
	var velocity := shot.velocity
	var bounces := shot.get_bounces_left()
	var exempt: bool = shot.get_shooter() == _tank and bounces == GameSession.match_rules.bounces
	var lifetime := shot.get_remaining_life()
	var hit := KinematicCollision2D.new()
	for index in range(DODGE_STEPS):
		if lifetime <= 0.0:
			break
		var motion := velocity * minf(dt, lifetime)
		lifetime -= dt
		while not motion.is_zero_approx() and shot.test_move(pose, motion, hit):
			pose.origin += hit.get_travel()
			if not hit.get_collider() is StaticBody2D or bounces == 0:
				if not exempt:
					path.append(pose.origin)
				return path
			bounces -= 1
			exempt = false
			velocity = velocity.bounce(hit.get_normal())
			motion = hit.get_remainder().bounce(hit.get_normal())
		pose.origin += motion
		path.append(Vector2.INF if exempt else pose.origin)
	return path


func _choose_dodge(tanks: Array) -> Vector2:
	var origin := _tank.global_position
	var horizon := 0.55 if _hard else 0.36
	var dt := horizon / DODGE_STEPS
	var paths: Array[PackedVector2Array] = []
	var danger := false
	for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
		if shot.is_queued_for_deletion():
			continue
		var shooter := shot.get_shooter()
		if shooter != null and not _tank.get_parent().can_damage(shooter, _tank):
			continue
		if shot.global_position.distance_to(origin) > 28.0 + (Bullet.SPEED + _tank.max_speed) * horizon:
			continue
		var path := _predict_flight(shot, dt)
		paths.append(path)
		for index in range(path.size()):
			var future := origin + _tank.get_actual_velocity() * dt * (index + 1)
			if minf(path[index].distance_to(origin), path[index].distance_to(future)) < 27.0:
				danger = true
				break
	if not danger:
		return Vector2.INF

	var best := Vector2.ZERO
	var best_score := -INF
	for drive: Vector2 in [Vector2.ZERO, Vector2.RIGHT, Vector2.LEFT, Vector2(1, 1), Vector2(1, -1), Vector2(-1, 1), Vector2(-1, -1)]:
		var point := origin
		var angle := _tank.global_rotation
		var score := 60.0
		for index in range(DODGE_STEPS):
			angle += drive.y * _tank.max_turn_speed * dt
			var next := point + Vector2.from_angle(angle) * drive.x * _tank.max_speed * dt
			if drive != Vector2.ZERO and not _maze.can_drive_between(point, next):
				score = -INF
				break
			for other: Tank in tanks:
				if other == _tank or other.health <= 0:
					continue
				var obstacle := other.global_position + other.get_actual_velocity() * dt * (index + 1)
				var clearance := _tank.get_turn_clearance() + other.get_turn_clearance()
				if next.distance_to(obstacle) < minf(clearance, point.distance_to(obstacle)):
					score = -INF
					break
			if score == -INF:
				break
			point = next
			for path in paths:
				if index < path.size():
					score = minf(score, point.distance_to(path[index]))
		if score > best_score:
			best_score = score
			best = drive
	return best


func _try_bank_shot() -> bool:
	if _bank_target != _target or _bank_check <= 0.0:
		_bank_target = _target
		_bank_check = 0.08 if _crazy else 0.18
		_find_bank_point()
	if _bank_point == Vector2.INF:
		_bank_until = 0.0
		return false
	if _bank_until <= 0.0:
		_bank_until = 0.85
	var origin := _tank.global_position
	var incoming := _bank_point - origin
	var error := angle_difference(_tank.global_rotation, incoming.angle())
	_drive = Vector2(0.0, error * maxf(4.0, _aim_gain))
	var heading := _tank.global_transform.x
	if absf(error) < 0.025 and _shot_wait <= 0.0:
		# 用实际炮口方向复核交点和反射后的射线，避免转向过程中目标已移走。
		var dot := heading.dot(_bank_normal)
		if dot < -0.15:
			var impact := origin + heading * (incoming.dot(_bank_normal) / dot)
			var outgoing := heading.bounce(_bank_normal)
			var offset := _target.global_position - impact
			if _crazy:
				offset = _predict_target(origin.distance_to(impact) + offset.length()) - impact
			var probe := impact + _bank_normal * 0.5
			if impact.distance_to(_bank_point) < 3.0 and offset.dot(outgoing) > 0.0 \
					and absf(offset.cross(outgoing)) < 10.0 and _clear_flight(origin, probe) \
					and _bank_exit_clear(probe, probe + outgoing * offset.length()):
				_fire()
				_bank_point = Vector2.INF
				_bank_until = 0.0
				return true
	if _bank_until <= 0.04:
		_bank_point = Vector2.INF
		_bank_check = 0.65
	return true


func _bank_exit_clear(probe: Vector2, end: Vector2) -> bool:
	if not _crazy:
		return _has_clear_shot_from(probe, end)
	# 预测点可能尚未有车体，检查沿途障碍和反弹自伤风险。
	var origin := _tank.global_position
	if Geometry2D.get_closest_point_to_segment(origin, probe, end).distance_to(origin) < 26.0:
		return false
	return _clear_flight(probe, end)


func _predict_target(distance: float) -> Vector2:
	var flight := clampf((distance - _muzzle_distance) / Bullet.SPEED, 0.0, 0.85)
	var motion := _target.get_actual_velocity() * flight
	if not motion.is_zero_approx():
		var hit := KinematicCollision2D.new()
		if _target.test_move(_target.global_transform, motion, hit):
			motion = hit.get_travel()
	return _target.global_position + motion


func _find_bank_point() -> void:
	_bank_point = Vector2.INF
	var origin := _tank.global_position
	var walls := _maze.all_wall_points()
	var best := INF
	for index in range(0, walls.size(), 2):
		var a := _maze.to_global(walls[index])
		var b := _maze.to_global(walls[index + 1])
		var tangent := a.direction_to(b)
		var normal := tangent.orthogonal()
		if (origin - a).dot(normal) < 0.0:
			normal = -normal
		# 镜像平面位于弹心接触墙面的位置。
		var surface := a + normal * (_maze.wall_width * 0.5 + Bullet.RADIUS)
		var target := _target.global_position
		var depth := (target - surface).dot(normal)
		if depth <= 0.0 or (origin - surface).dot(normal) <= 0.0:
			continue
		var mirrored := target - normal * 2.0 * depth
		var travel := mirrored - origin
		if _crazy:
			if travel.length() > SHOT_RANGE + _target.max_speed * 0.85:
				continue
			target = _predict_target(travel.length())
			depth = (target - surface).dot(normal)
			if depth <= 0.0:
				continue
			travel = target - normal * 2.0 * depth - origin
		if travel.length() > minf(SHOT_RANGE, Bullet.SPEED * GameSession.match_rules.lifetime) or travel.normalized().dot(normal) > -0.2:
			continue
		var impact := origin + travel * ((surface - origin).dot(normal) / travel.dot(normal))
		var along := (impact - a).dot(tangent)
		if along < 8.0 or along > a.distance_to(b) - 8.0 or impact.distance_to(origin) < 45.0:
			continue
		var turn := absf(angle_difference(_tank.global_rotation, travel.angle()))
		var score := travel.length() + turn * 100.0
		if turn > 1.65 or score >= best:
			continue
		if Geometry2D.get_closest_point_to_segment(origin, impact, target).distance_to(origin) < 26.0:
			continue
		var probe := impact + normal * 0.5
		if _clear_flight(origin, probe) and _bank_exit_clear(probe, target):
			best = score
			_bank_point = impact
			_bank_normal = normal


func _recover_if_blocked(delta: float) -> bool:
	var moved := _tank.global_position.distance_to(_last_position)
	var turned := absf(angle_difference(_last_rotation, _tank.global_rotation))
	_last_position = _tank.global_position
	_last_rotation = _tank.global_rotation
	if _escape_left <= 0.0:
		var command: Vector2 = _tank.get_drive_command()
		var trying := absf(command.x) > 0.2 or absf(command.y) > 0.25
		if trying and moved < 8.0 * delta and (absf(command.x) > 0.2 or turned < 0.1 * delta):
			_blocked_time += delta
		else:
			_blocked_time = 0.0
		if _blocked_time < 0.45:
			return false
		_blocked_time = 0.0
		_escape_left = _rng.randf_range(0.22, 0.38)
		_escape_direction = -signf(command.x)
		if is_zero_approx(_escape_direction):
			_escape_direction = 1.0 if _rng.randf() < 0.5 else -1.0
		_reposition = Vector2.INF
		_refresh_left = 0.0
	_escape_left -= delta
	_drive = Vector2(_escape_direction * 0.8, 0.0)
	if _escape_left <= 0.0:
		_refresh_left = 0.0
	return true


func _aim_offset() -> Vector2:
	var origin := _tank.global_position
	var offset := _target.global_position - origin
	if _crazy:
		var aim := _predict_target(offset.length())
		aim = _predict_target(origin.distance_to(aim))
		if _clear_flight(origin, aim):
			return aim - origin
		return offset
	var velocity: Vector2 = _target.get_actual_velocity()
	var predicted := offset
	# 从炮口开始计算飞行时间，限制远距离外推，避免朝墙后的预测点开炮。
	for iteration in range(2):
		var flight := clampf((predicted.length() - _muzzle_distance) / Bullet.SPEED, 0.0, 0.55)
		predicted = offset + velocity * flight
	if predicted.distance_squared_to(offset) < 4.0 or predicted.length() > SHOT_RANGE:
		return offset
	if not _maze.can_drive_between(_target.global_position, origin + predicted):
		return offset
	return predicted if _clear_flight(origin, origin + predicted) else offset


func _follow_path() -> void:
	var origin := _tank.global_position
	while _waypoint < _path.size() and origin.distance_to(_path[_waypoint]) < REPOSITION_REACHED:
		_waypoint += 1
	if _waypoint >= _path.size():
		_drive = Vector2.ZERO
		return
	while _waypoint + 1 < _path.size() and _maze.can_drive_between(origin, _path[_waypoint + 1]):
		_waypoint += 1
	_drive_toward(_path[_waypoint], 0.85)


func _drive_toward(destination: Vector2, throttle: float) -> void:
	var heading := (destination - _tank.global_position).angle()
	var error := wrapf(heading - _tank.global_rotation, -PI, PI)
	var speed := throttle * clampf((0.85 - absf(error)) / 0.65, 0.0, 1.0)
	_drive = Vector2(speed, error * 3.0)


func _watch_progress(delta: float) -> void:
	if _target != _progress_target:
		_reset_progress()
		return
	if int(_target.get("health")) < _progress_target_health:
		_reset_progress()
		return
	var distance := _tank.global_position.distance_to(_target.global_position)
	_best_target_distance = minf(_best_target_distance, distance)
	_progress_left -= delta
	if _progress_left <= 0.0:
		if _reposition != Vector2.INF:
			_reposition = Vector2.INF
			_refresh_left = 0.0
		elif _crazy and _has_clear_shot(_target.global_position):
			# 连续对射没有造成伤害时，短暂脱离原射线。
			_choose_attack_position(true)
			if _reposition != Vector2.INF:
				_flank_left = 0.85
				_refresh_left = _flank_left
		elif _progress_target_distance - _best_target_distance < PROGRESS_DISTANCE \
				and not _has_clear_shot(_target.global_position):
			_choose_attack_position()
		_reset_progress()


func _reset_progress() -> void:
	_progress_target = _target
	_progress_target_health = 0 if _target == null else int(_target.get("health"))
	_progress_target_distance = INF if _target == null else _tank.global_position.distance_to(_target.global_position)
	_best_target_distance = _progress_target_distance
	_progress_left = PROGRESS_WINDOW


func _choose_attack_position(require_sight := false) -> void:
	var origin := _tank.global_position
	var start_id := _routes.get_closest_point(origin)
	var best_path := PackedVector2Array()
	var best_point := Vector2.INF
	var best_score := INF
	for point_id in _routes.get_point_ids():
		var point := _routes.get_point_position(point_id)
		if point.distance_to(origin) < REPOSITION_REACHED or point.distance_to(_target.global_position) < 80.0:
			continue
		if require_sight and (point.distance_to(origin) > 320.0 or not _has_clear_shot_from(point, _target.global_position)):
			continue
		var route := _routes.get_point_path(start_id, point_id)
		if route.size() < 2:
			continue
		var path_length := 0.0
		for index in range(1, route.size()):
			path_length += route[index - 1].distance_to(route[index])
		var score := path_length + point.distance_to(_target.global_position) * 0.22
		if require_sight:
			# 接近敌方侧面，尽量避开其当前的炮口方向。
			var facing := _target.global_transform.x.dot(_target.global_position.direction_to(point))
			score += facing * 95.0
			var sight := origin.direction_to(_target.global_position)
			var lateral := absf(sight.cross(point - origin))
			score -= minf(lateral, 110.0) * 0.85
			score += absf(point.distance_to(_target.global_position) - 165.0) * 0.4
		else:
			if _has_clear_shot_from(point, _target.global_position):
				score -= 120.0
			score += _rng.randf() * 12.0
		score += _position_bias(point)
		if score < best_score:
			best_score = score
			best_point = point
			best_path = route
	if best_point == Vector2.INF:
		return
	_reposition = best_point
	_path = best_path
	_waypoint = 1 if _maze.can_drive_between(origin, best_path[1]) else 0


func _team_bias(_enemy: Tank) -> float:
	return 0.0


func _position_bias(_point: Vector2) -> float:
	return 0.0


func _plan_route(opponents: Array) -> void:
	var previous_target := _target
	_refresh_left = 0.18 if _nightmare else TARGET_REFRESH
	var origin := _tank.global_position
	var start := _routes.get_closest_point(origin)
	var selected: Tank
	var nearest := INF
	for opponent in opponents:
		if opponent == _tank or opponent.get("health") == 0:
			continue
		if int(opponent.get("alliance")) == int(_tank.get("alliance")):
			continue
		var destination: Vector2 = opponent.global_position
		var score := origin.distance_to(destination)
		if _has_clear_shot_from(origin, destination, opponent):
			score -= 250.0
			if _crazy:
				# 优先消灭一发可击毁的目标，并尽快压制正朝自己瞄准的敌人。
				if opponent.health == 1:
					score -= 140.0
				if opponent.global_transform.x.dot(destination.direction_to(origin)) > 0.94:
					score -= 85.0
				score += absf(_tank.global_transform.x.angle_to(destination - origin)) * 48.0
		elif not _maze.can_drive_between(origin, destination):
			var route := _routes.get_point_path(start, _routes.get_closest_point(destination))
			if route.is_empty():
				continue
			score = origin.distance_to(route[0]) + destination.distance_to(route[-1])
			for index in range(1, route.size()):
				score += route[index - 1].distance_to(route[index])
		score += _team_bias(opponent)
		if opponent == previous_target:
			score -= 65.0
		if score < nearest:
			nearest = score
			selected = opponent
	_target = selected
	_path.clear()
	_waypoint = 0
	if _target == null:
		if previous_target != null:
			_reset_progress()
		return
	if _target != previous_target:
		_flank_left = 0.0
		_reset_progress()

	var destination := _target.global_position
	if _maze.can_drive_between(origin, destination):
		_path.append(destination)
		return
	if _crazy and not _has_clear_shot(destination):
		_choose_attack_position(true)
		if _reposition != Vector2.INF:
			_refresh_left = 0.45
			return
	var goal := _routes.get_closest_point(destination)
	_path = _routes.get_point_path(start, goal)
	if _path.size() > 1 and _maze.can_drive_between(origin, _path[1]):
		_waypoint = 1


func _has_clear_shot(end: Vector2) -> bool:
	return _has_clear_shot_from(_tank.global_position, end)


func _has_clear_shot_from(origin: Vector2, end: Vector2, candidate: CharacterBody2D = null) -> bool:
	if candidate == null:
		candidate = _target
	var reach := minf(SHOT_RANGE, Bullet.SPEED * GameSession.match_rules.lifetime)
	if origin.distance_squared_to(end) > reach * reach:
		return false
	var space := _tank.get_world_2d().direct_space_state
	var ray := PhysicsRayQueryParameters2D.create(origin, end, 3, [_tank.get_rid()])
	var hit := space.intersect_ray(ray)
	if hit.get("collider") != candidate:
		return false
	return _clear_flight(origin, hit["position"], candidate)


func _clear_flight(origin: Vector2, contact: Vector2, candidate: CharacterBody2D = null) -> bool:
	if candidate == null:
		candidate = _target
	var space := _tank.get_world_2d().direct_space_state
	var sweep := PhysicsShapeQueryParameters2D.new()
	sweep.shape = _shot_shape
	sweep.transform = Transform2D(0.0, origin)
	sweep.motion = contact - origin
	sweep.collision_mask = 3
	sweep.exclude = [_tank.get_rid(), candidate.get_rid()]
	var travel := space.cast_motion(sweep)
	return travel[0] >= 1.0
