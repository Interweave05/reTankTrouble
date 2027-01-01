extends "res://arena/tank_ai.gd"

const Danger := preload("res://arena/nightmare_danger.gd")
const Model := preload("res://arena/opponent_model.gd")
const BANK_RANGE := 680.0
const CLOSE_GAP := 45.0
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
var _last_suggestion := Vector2.INF
var _last_target_position := Vector2.ZERO
var _last_heading := 0.0
var _last_origin := Vector2.ZERO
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
var _ammo := -1
var _free_slots := -1
var _ready := false
var _enemy_ammo := -1
var _enemy_wait := 0.0
var _shot_cost := 0.0
var _return_risk := 0.0
var _burst_limit := 1
var _drive_age := 0.0
var _imminent := false
var _following_route := false
var _closing := false
var _shot_aim := Vector2.ZERO
var _stalemate_time := 0.0
var _breakout_left := 0.0


func _init(tank: Tank, maze: Maze, routes: AStar2D, mode: int, plans: Dictionary,
		rules: RoundRules, budget: FrameBudget = FrameBudget.new()) -> void:
	super(tank, maze, routes, mode, rules)
	_aim_gain = 22.0
	_danger = Danger.new(tank)
	_plans = plans
	_budget = budget
	_danger.wall_cache = budget.wall_cache
	_warmup = budget.count
	_scan_left = _warmup * 0.035
	budget.count += 1


func _new_model(enemy: Tank) -> Model:
	return Model.new(enemy)


func _think(delta: float, tanks: Array) -> void:
	_budget.begin()
	_check -= delta
	_drive_age += delta
	_breakout_left -= delta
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
			_models[other] = _new_model(other)
		_models[other].observe(delta)

	# 基类提供本帧可行的射击与寻路建议，最终动作由滚动规划选定。
	var previous := _target
	var progress_health := _progress_target_health
	var was_requested := _requested
	_requested = false
	var previous_ammo := _ammo
	var was_ready := _ready
	_ammo = _rules.ammo_remaining(_tank)
	_free_slots = _rules.free_projectile_slots(_tank)
	_ready = _ammo != 0 and _free_slots != 0 and _rules.protection_left <= 0 and _tank.get_fire_cooldown() <= 0.0
	if _ammo == 0 or _free_slots == 0:
		_bank_heading = Vector2.ZERO
	super._think(delta, tanks)
	if previous != _target or _recovering:
		_reset_plan()
	if _target == null or _recovering:
		return
	if previous != _target or _target.health < progress_health:
		_pressure = 0.0
		_stalemate_time = 0.0
		_breakout_left = 0.0
	elif _visible:
		_pressure = minf(1.0, _pressure + delta / 4.0)
	if _ammo != 0:
		_stalemate_time += delta
		if _stalemate_time >= 3.5 and _breakout_left <= 0.0:
			_start_breakout()
	_model = _models[_target]
	var previous_enemy_ammo := _enemy_ammo
	var enemy_was_ready := _enemy_wait <= 0.0
	_enemy_ammo = _rules.ammo_remaining(_target)
	_enemy_wait = _target.get_fire_cooldown()
	if _enemy_ammo == 0 or _rules.free_projectile_slots(_target) == 0:
		_enemy_wait = INF
	var weapons_changed := previous_ammo != _ammo or was_ready != _ready \
			or previous_enemy_ammo != _enemy_ammo or enemy_was_ready != (_enemy_wait <= 0.0)
	if weapons_changed:
		_check = 0.0
		_permit = false
	var suggested := _drive.clamp(-Vector2.ONE, Vector2.ONE)
	var new_request := _requested and not was_requested
	var nearby := _tank.global_position.distance_squared_to(_target.global_position) < 220.0 * 220.0
	var danger := (_check <= 0.00001 or _check > 0.05) and _has_nearby_shot()
	var urgent := _requested or nearby or danger
	# 只在尚无计划时用基础建议起步。预算延后期间保持上一条完整指令。
	if _warmup > 0 and not urgent:
		_warmup -= 1
		_control = suggested
		return
	_warmup = 0
	_drive = _control
	if new_request or _check <= 0.00001 or (urgent and _check > 0.05):
		var needs_plan := danger or new_request or weapons_changed or _deferred_frames > 0 or _plan_changed(suggested)
		var can_defer := not urgent and _budget.count > 1 and _deferred_frames < 2
		if needs_plan and can_defer and Time.get_ticks_usec() >= _budget.deadline:
			_deferred_frames += 1
			return
		if needs_plan:
			_decide(tanks, suggested, danger)
			_drive = _control
		_deferred_frames = 0
		_check = 0.05 if urgent or _visible or _budget.count == 1 else 0.1
	if _ready and _requested and _permit and _friendly_clear():
		super._fire()
		_permit = false


func _reset_plan() -> void:
	_search.reset()
	_plans.erase(_tank)
	_control = _drive.clamp(-Vector2.ONE, Vector2.ONE)
	_drive_age = 0.0
	_last_suggestion = Vector2.INF
	_permit = false
	_check = 0.0
	_deferred_frames = 0
	_cover = Vector2.INF
	_peek = Vector2.INF
	_withdraw = false
	_peek_time = 0.0


func _start_breakout() -> void:
	# 错开两车的换位时机，优先借用现有侧翼路线。
	_stalemate_time = -_rng.randf_range(0.0, 1.0)
	_breakout_left = _rng.randf_range(0.9, 1.6)
	if _reposition == Vector2.INF:
		_choose_attack_position(_visible)
	if _reposition != Vector2.INF:
		_flank_left = _breakout_left
		_refresh_left = _breakout_left
	_peek = Vector2.INF
	_cover = Vector2.INF
	_bank_heading = Vector2.ZERO
	_check = 0.0
	_search.reset()
	_last_suggestion = Vector2.INF


func _has_nearby_shot() -> bool:
	for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
		if shot.is_queued_for_deletion():
			continue
		if shot.global_position.distance_squared_to(_tank.global_position) < 180.0 * 180.0:
			return true
	return false


func _plan_changed(suggested: Vector2) -> bool:
	# 与上次实际搜索时的状态比较，微小变化可以积累，静止时最多保留一个预测周期。
	return (
		_last_suggestion == Vector2.INF
		or _search.elapsed >= Danger.HORIZON
		or _blocked_time > 0.0
		or (_requested and _search.elapsed >= 0.1)
		or suggested.distance_squared_to(_last_suggestion) >= 0.4 * 0.4
		or _tank.global_position.distance_squared_to(_last_origin) >= 12.0 * 12.0
		or _target.global_position.distance_squared_to(_last_target_position) >= 12.0 * 12.0
		or absf(angle_difference(_last_heading, _tank.global_rotation)) >= 0.15
		or _visible != _has_clear_shot(_target.global_position)
	)


func _fire() -> void:
	_requested = _ready


func _needs_clean_hit() -> bool:
	return _ammo > 0 and _ammo <= _target.health


func _decisive_duel() -> bool:
	if _target == null:
		return false
	if _tank.fire_interval < 1.0 or _tank.health > 2 or _target.health > 2:
		return false
	var enemy_ammo := _rules.ammo_remaining(_target)
	return (_tank.health == 1 or _target.health == 1) \
			and _ammo > 0 and _ammo <= 2 and enemy_ammo > 0 and enemy_ammo <= 2


func _combat_throttle(error: float) -> float:
	if absf(error) > 0.55:
		return 0.0
	var origin := _tank.global_position
	var gap := origin.distance_to(_target.global_position)
	if _ready and _needs_clean_hit():
		return _clear_throttle(1.0) if gap > CLOSE_GAP else 0.0
	# 双方的剩余弹药都只够按当前血量逐发击杀时，长冷却不应把终结距离再次拉开。
	# 真实来弹仍由 _score_plan 的危险评分打断接近。
	if _decisive_duel() and gap > CLOSE_GAP:
		return _clear_throttle(0.75)
	var enemy_can_shoot := _rules.ammo_remaining(_target) != 0 and _rules.free_projectile_slots(_target) != 0
	var retreat := _ammo == 0 or _free_slots == 0 or _shot_wait > 0.6 * _tank.fire_interval
	var throttle := 0.0
	if enemy_can_shoot and (gap < 105.0 or (retreat and gap < 185.0)):
		throttle = -0.85
	elif _ammo != 0 and (gap > 210.0 or (_ready and gap > 145.0)):
		throttle = 0.75
	return _clear_throttle(throttle)


func _avoid_shots(_delta: float, _tanks: Array) -> bool:
	# 预测来弹和主动进攻在 _decide 中一起评分。
	return false


func _aim_offset() -> Vector2:
	if _needs_clean_hit():
		return _target.global_position - _tank.global_position
	if _models.has(_target):
		var model := _models[_target]
		model.predict(_tank.global_position, _muzzle_distance)
		if _clear_flight(_tank.global_position, model.aim):
			return model.aim - _tank.global_position
	return super._aim_offset()


func _team_bias(enemy: Tank) -> float:
	if _rules.ammo_remaining(enemy) == 0:
		return 340.0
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


func _decide(tanks: Array, suggested: Vector2, nearby_shot: bool) -> void:
	var origin := _tank.global_position
	_last_suggestion = suggested
	_last_origin = origin
	_last_heading = _tank.global_rotation
	_last_target_position = _target.global_position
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
	_update_tactics(origin, nearby_shot)
	_danger.rebuild(tanks, _rules)
	_imminent = _danger.imminent_hit(_control)
	_following_route = _ammo != 0 and _waypoint < _path.size() and _goal == _path[_waypoint] \
			and _bank_heading == Vector2.ZERO and not _imminent and not nearby_shot
	var heading := _tank.global_transform.x
	_chance = 0.0
	if _visible and _needs_clean_hit():
		_shot_aim = _target.global_position
		_chance = _model.close_shot_chance(origin, heading, _muzzle_distance)
	elif _visible:
		_model.predict(origin, _muzzle_distance)
		_shot_aim = _model.aim
		_chance = _model.chance(origin, heading)
	_denial = 0.0
	if _visible and _ready and (_ammo < 0 or _ammo > _target.health + 1):
		var allied_shots := []
		for shot: Bullet in _tank.get_tree().get_nodes_in_group("projectiles"):
			var shooter := shot.get_shooter() as Tank
			if shooter != null and shooter.alliance == _tank.alliance:
				allied_shots.append(shot)
		_denial = _model.denial(origin, heading, allied_shots)
		if not _requested and _denial >= 0.5 and _chance >= 0.12 and _tank.health > 1:
			_requested = _clear_flight(origin, origin + heading * origin.distance_to(_target.global_position))
	_return_risk = 0.0
	if _requested and _visible and GameSession.match_rules.self_damage and GameSession.match_rules.bounces > 0:
		_return_risk = _return_fire_cost(origin, heading)
	var deadline := 0
	if _budget.count > 1:
		var share := roundi(250000.0 / Engine.physics_ticks_per_second / _budget.count)
		deadline = mini(_budget.deadline, Time.get_ticks_usec() + share)
	var selected := _choose_plan(suggested, deadline)
	if signf(selected.x) != signf(_control.x):
		_drive_age = 0.0
	_control = selected
	_permit = _search.fire
	_plans[_tank] = {"target": _target, "goal": _goal, "heading": heading, "firing": _requested and _permit}


func _choose_plan(suggested: Vector2, deadline: int) -> Vector2:
	return _search.choose(suggested, _rng, _score_plan.bind(suggested), _control, deadline)


func _return_fire_cost(origin: Vector2, heading: Vector2) -> float:
	var reach: float = Bullet.SPEED * GameSession.match_rules.lifetime
	var hit := _danger.wall_hit(origin, heading, reach * 0.5)
	if hit.is_empty():
		return 0.0
	var impact: Vector2 = hit.position
	var end := impact + heading.bounce(hit.normal) * (reach - origin.distance_to(impact))
	var miss := Geometry2D.get_closest_point_to_segment(origin, impact, end).distance_to(origin)
	return 42.0 * (1.0 - _chance) * clampf(1.0 - miss / 32.0, 0.0, 1.0)


func _update_tactics(origin: Vector2, nearby_shot: bool) -> void:
	# 在场弹丸何时消失并不确定，只给当前能容纳的后续射击计分。
	_burst_limit = mini(3, _target.health)
	if _ammo >= 0:
		_burst_limit = mini(_burst_limit, _ammo)
	if _free_slots >= 0:
		_burst_limit = mini(_burst_limit, _free_slots)
	var scarcity := 0.0
	if _ammo > 0:
		var needed := 0
		for enemy: Tank in _models:
			if enemy.health > 0 and enemy.alliance != _tank.alliance:
				needed += enemy.health
		scarcity = clampf(float(needed + 1) / _ammo, 0.0, 1.0)
	_shot_cost = 18.0 * scarcity
	if _ammo == 1:
		_shot_cost += 12.0
	# 长冷却只延长无法还击的时间，避免将当前驾驶动作外推至下一次装填。
	var exposed_time := maxf(0.0, _tank.fire_interval - _enemy_wait)
	_shot_cost += 8.0 * exposed_time
	_shot_cost = minf(_shot_cost, 35.0 * float(weights.attack))

	var away := _target.global_position.direction_to(origin)
	_closing = _visible and _flank_left <= 0.0 \
			and ((_ready and _needs_clean_hit()) or _decisive_duel())
	if _ammo == 0:
		_peek = Vector2.INF
		_withdraw = false
		_goal = origin
		if _visible and _enemy_ammo != 0:
			_goal = _cover if _cover != Vector2.INF else origin + away * 100.0
		return
	if _closing:
		_goal = _target.global_position + away * CLOSE_GAP
		return
	if _breakout_left > 0.0 and not nearby_shot:
		if _flank_left <= 0.0 and _visible:
			_goal = _target.global_position + away * 65.0
		return
	if _visible and _ready and _enemy_wait > 0.2:
		_goal = _target.global_position + away * 78.0
	elif _visible and (_free_slots == 0 or _shot_wait > _enemy_wait + 0.15):
		_goal = origin + away * 85.0
	_update_cover(origin)


# 记住出墙角前最后一个有掩护的位置，探头后根据敌方冷却决定撤回或抢枪。
func _update_cover(origin: Vector2) -> void:
	var reloading := _free_slots == 0 or _shot_wait > maxf(0.08, _tank.fire_interval * 0.2)
	var bait := _enemy_ammo == 1 and _enemy_wait <= 0.0 and _tank.health > 1
	if _peek != Vector2.INF:
		if _peek_time <= 0.0:
			_peek = Vector2.INF
			_cover = Vector2.INF
			_withdraw = false
			_peek_time = 0.6
			return
		if _enemy_wait > _shot_wait or (not reloading and origin.distance_to(_cover) < 8.0):
			_withdraw = false
		elif reloading or (bait and _visible):
			_withdraw = true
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
	if _enemy_wait > _shot_wait + 0.05 or _requested:
		return
	# 对手只剩一发时，短暂露头后优先缩回掩体，不拿自己的最后一发换压制。
	var direction := _cover.direction_to(origin)
	if absf(direction.dot(_tank.global_transform.x)) < 0.68:
		return
	var retreat := _cover - direction * 22.0
	if not _maze.can_drive_between(origin, retreat) or _clear_flight(retreat, _target.global_position):
		return
	_cover = retreat
	_peek = origin + direction * (3.0 if bait else 9.0)
	_withdraw = true
	_peek_time = maxf(0.52, _shot_wait + 0.12)
	_goal = retreat


func _score_plan(sequence: PackedVector2Array, suggested: Vector2) -> Vector2:
	var first := sequence[0]
	var pose := _tank.global_transform
	var contact := KinematicCollision2D.new()
	var score := -first.distance_to(_control) * 2.0 - first.distance_to(suggested) * 5.0
	if not _imminent and _blocked_time <= 0.0:
		# 保留短时油门方向，转向仍可追踪目标。危险或受阻时允许立即变向。
		if signf(first.x) != signf(_control.x) and _control.x != 0.0:
			if _drive_age < 0.13 and not _visible:
				return Vector2(-INF, 0.0)
			score -= 18.0 if _drive_age < 0.13 else 3.0
			if first.x * _control.x < 0.0:
				score -= 18.0 if _closing else 6.0
		if first.y * _control.y < 0.0:
			score -= 2.5
	if _following_route:
		score -= first.distance_to(suggested) * 16.0
	var future_shot := 0.0
	var after_reload := 0.0
	var next_followup := _tank.fire_interval
	var followups := 0
	var reward := (108.0 if _target.health == 1 else 65.0) * float(weights.attack)
	var aim := _shot_aim if _visible else _goal
	if _ammo == 0 or (_flank_left > 0.0 and not _requested):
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
		if _ammo != 0:
			score -= float(weights.aim) * angle * (2.4 if _visible else 1.2)
		if _visible and _burst_limit > 0 and time >= _shot_wait and angle < 0.24:
			var accuracy := clampf(1.0 - absf(pose.x.cross(offset)) / 32.0, 0.0, 1.0)
			var confidence := lerpf(0.75, 0.55, _pressure)
			var value := maxf(0.0, accuracy * reward * confidence - _shot_cost) / (1.0 + time)
			future_shot = maxf(future_shot, value)
			if followups + 1 < _burst_limit and time >= next_followup and value > 0.0:
				followups += 1
				after_reload += value * pow(0.55, followups)
				next_followup = time + _tank.fire_interval
		if index == 3 or index == Danger.STEPS - 1:
			var gain := _tank.global_position.distance_to(_goal) - pose.origin.distance_to(_goal)
			var progress_weight := 1.2 if _peek != Vector2.INF else 0.32
			if _closing:
				progress_weight = 1.1 if _decisive_duel() else 0.65
			elif _following_route:
				progress_weight = 0.95 if index == 3 else 0.18
			score += float(weights.progress) * gain * progress_weight
			for friend in _friends:
				var relative := pose.origin - friend.global_position
				if (relative - friend.get_actual_velocity() * time).length() < 54.0:
					score -= 32.0
				if not _plans.has(friend):
					continue
				var plan: Dictionary = _plans[friend]
				var line: Vector2 = plan.heading
				if (plan.firing or _ammo == 0) and relative.dot(line) > 0 and absf(relative.cross(line)) < 26.0:
					score -= 90.0
	# 对比现在开炮后等冷却与保留下一次更好射击机会的收益。
	var now := -INF
	if _requested and _ready:
		var chance := _chance if _visible else 0.82 - 0.12 * _bank_count
		now = reward * chance + 18.0 * _denial - _shot_cost - _return_risk + after_reload
		# 备弹刚好足够击毁目标时，每一发都要留给有把握的机会。
		var threshold := lerpf(0.64, 0.43, _pressure)
		if _target.health == 1:
			threshold -= 0.08
		if _needs_clean_hit() and chance < threshold:
			now = -INF
	return Vector2(score + maxf(now, future_shot), 1.0 if now > future_shot else 0.0)


# 360° 粗扫；反射一次后角度误差符号翻转，两次后恢复。
func _try_bank_shot() -> bool:
	if _ammo == 0 or _free_slots == 0 or _breakout_left > 0.0 or _needs_clean_hit():
		_bank_heading = Vector2.ZERO
		return false
	var max_bounces := mini(2, GameSession.match_rules.bounces)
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
			for bounce in range(1, max_bounces + 1):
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
	_drive = Vector2(0.0, error * _aim_gain)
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
