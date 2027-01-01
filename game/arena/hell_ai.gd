extends "res://arena/nightmare_ai.gd"

const Opponent := preload("res://arena/hell_opponent.gd")
const CENTER_AIM_RANGE := 86.0


func _new_model(enemy: Tank) -> Model:
	# 跨局只保留当前比赛各席位的统计，场景重载后重新绑定车辆。
	var pair := Vector2i(_tank.get_index(), enemy.get_index())
	if not GameSession.opponent_reactions.has(pair):
		GameSession.opponent_reactions[pair] = {}
	return Opponent.new(enemy, _danger, GameSession.opponent_reactions[pair])


func _aim_offset() -> Vector2:
	var model := _models[_target] as Opponent
	var spare_ammo := _ammo < 0 or _ammo > _target.health + 1
	model.set_suppression(spare_ammo and _free_slots != 0 and _tank.get_fire_cooldown() < 0.15)
	var offset := _target.global_position - _tank.global_position
	if offset.length() < CENTER_AIM_RANGE:
		return offset
	return super._aim_offset()


func _update_tactics(origin: Vector2, nearby_shot: bool) -> void:
	super._update_tactics(origin, nearby_shot)
	_danger.duel_target = null
	if not _visible or _ammo == 0 or _free_slots == 0 or _withdraw:
		return
	# 对手需要转身或重新装填时抢占近射位，实弹危险仍按完整权重计算。
	var offset := origin - _target.global_position
	var turn := absf(_target.global_transform.x.angle_to(offset)) / _target.max_turn_speed
	var enemy_ready := maxf(_enemy_wait, turn)
	if _tank.get_fire_cooldown() > enemy_ready + 0.12:
		return
	_danger.duel_target = _target
	_flank_left = 0.0
	_closing = true
	_goal = _target.global_position + offset.normalized() * CLOSE_GAP


func _combat_throttle(error: float) -> float:
	if _ready and absf(error) < 0.65 and _tank.global_position.distance_to(_target.global_position) > CLOSE_GAP:
		return _clear_throttle(1.0)
	return super._combat_throttle(error)


func _choose_plan(suggested: Vector2, deadline: int) -> Vector2:
	if not _visible or _ammo == 0 or _following_route:
		return super._choose_plan(suggested, deadline)
	var model := _model as Opponent
	model.predict(_tank.global_position, _muzzle_distance)
	var gap := _tank.global_position.distance_to(_target.global_position)
	if gap < CENTER_AIM_RANGE:
		_shot_aim = _target.global_position
		var guaranteed := _model.close_shot_chance(_tank.global_position, _tank.global_transform.x, _muzzle_distance)
		_chance = maxf(_chance, guaranteed)
	if _requested and not _needs_clean_hit() and _chance >= 0.35:
		_chance = minf(1.0, _chance + 0.16)
	# 留一部分时间给对手分支，降低交叉变异代数优先于放弃复评。
	var search_deadline := maxi(1, deadline - 750) if deadline > 0 else 0
	var selected := super._choose_plan(suggested, search_deadline)
	if deadline > 0 and Time.get_ticks_usec() >= deadline:
		return selected
	return _search.refine(_duel_score.bind(model))


# 双方同时行动。对每条候选计划，比较各反应下双方最早可用的射击窗口。
# 预期收益利用对手习惯，最差分支防止过分依赖单一预判。
func _duel_score(sequence: PackedVector2Array, fire: bool, model: Opponent) -> float:
	var poses: Array[Transform2D] = [_tank.global_transform]
	var pose := _tank.global_transform
	var contact := KinematicCollision2D.new()
	# 每两步对齐一次敌我时间轴。后半段保持末步输入，供在途弹丸计算交点。
	for step in range(0, sequence.size(), 2):
		pose = Opponent.advance(_tank, pose, sequence[step], Danger.DT, contact)
		pose = Opponent.advance(_tank, pose, sequence[step + 1], Danger.DT, contact)
		poses.append(pose)
	while poses.size() <= Opponent.STEPS:
		pose = Opponent.advance(_tank, pose, sequence[-1], Opponent.STEP, contact)
		poses.append(pose)
	var ready := _tank.fire_interval if fire else maxf(Danger.DT, _tank.get_fire_cooldown())
	if _free_slots == 0 or (fire and (_ammo == 1 or _free_slots == 1)):
		ready = INF
	var expected := 0.0
	var worst := INF
	for index in range(model.replies.size()):
		var reply := model.replies[index]
		var attack := _window(poses, reply.poses, ready)
		var counter := _window(reply.poses, poses, _enemy_wait, index == 0)
		if reply.covered and _target.health == 1:
			counter *= 0.5
		var value := attack * 35.0 - counter * 43.0 * _risk_weight
		expected += model.weights[index] * value
		worst = minf(worst, value)
	return lerpf(expected, worst, 0.35)


func _window(shooter: Array[Transform2D], victim: Array[Transform2D], ready: float, track := false) -> float:
	if ready > Danger.HORIZON:
		return 0.0
	var best := 0.0
	var heading := shooter[0].x
	for step in range(Danger.STEPS / 2 + 1):
		var pose := shooter[step]
		var offset := victim[step].origin - pose.origin
		if track and step > 0:
			# 停车分支允许对手跟随我方走位转动车身，受实际转速限制。
			var turn := _target.max_turn_speed * Opponent.STEP
			heading = heading.rotated(clampf(heading.angle_to(offset), -turn, turn))
		elif not track:
			heading = pose.x
		if step * Opponent.STEP < ready:
			continue
		var flight := maxf(0.0, (offset.length() - _muzzle_distance) / Bullet.SPEED)
		var arrival := step + flight / Opponent.STEP
		if arrival > Opponent.STEPS or flight > GameSession.match_rules.lifetime:
			continue
		var before := floori(arrival)
		var target := victim[before].origin.lerp(victim[ceili(arrival)].origin, arrival - before)
		offset = target - pose.origin
		var miss := absf(heading.cross(offset))
		if heading.dot(offset) <= 0.0 or miss > 24.0:
			continue
		var score := clampf((24.0 - miss) / 10.0, 0.0, 1.0) / (1.0 + arrival * Opponent.STEP)
		if score > best and _danger.wall_hit(pose.origin, offset.normalized(), offset.length()).is_empty():
			best = score
	return best
