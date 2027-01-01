extends SceneTree

var session
var roster
var port: int
var failures := 0


func _initialize() -> void:
	var socket := TCPServer.new()
	if socket.listen(0, "127.0.0.1") != OK:
		quit(2)
		return
	port = socket.get_local_port()
	OS.set_environment("TANK_AGENT_BIND", "127.0.0.1")
	OS.set_environment("TANK_AGENT_PORT", str(port))
	socket.stop()
	run.call_deferred()


func run() -> void:
	session = root.get_node("GameSession")
	roster = load("res://arena/local_roster.gd")
	await check_cooldowns()
	await check_lifetime()
	await check_simultaneous_fire()
	await check_empty_ammo()
	await check_hell_ai()
	await check_external_agent()
	print("战斗与外部 AI 回归，失败 %d 项" % failures)
	quit(1 if failures else 0)


func check(condition: bool, message: String) -> void:
	if not condition:
		printerr(message)
		failures += 1


func start(rules: Dictionary, first_mode: int) -> void:
	rules.merge({"rounds": 1, "seconds": 0, "open_field": true, "bounces": 0})
	var modes := PackedInt32Array([first_mode, roster.ControlMode.ARROWS, 0, 0])
	session.start_configured(rules, modes, roster.default_teams())
	await scene_changed
	await physics_frame


func check_cooldowns() -> void:
	await start({}, roster.ControlMode.WASD)
	var tank = current_scene._team_tanks[0]
	tank.position = Vector2(180, 324)
	tank.rotation = PI
	var rules = current_scene._rules
	for units in range(2, 41):
		tank.fire_interval = session.MatchSettings.normalize({"cooldown": units * 0.05}).cooldown
		check(rules.try_fire(tank), "冷却结束后开火失败")
		var ticks := 0
		while not rules.can_fire(0) and ticks < 130:
			ticks += 1
			await physics_frame
		check(ticks == units * 3, "冷却 %.2f 秒实际用了 %d 帧" % [tank.fire_interval, ticks])


func check_lifetime() -> void:
	await start({"lifetime": 1.0}, roster.ControlMode.WASD)
	var tank = current_scene._team_tanks[0]
	tank.position = Vector2(100, 324)
	tank.rotation = 0.0
	current_scene._rules.try_fire(tank)
	var shot = get_first_node_in_group("projectiles")
	var origin: Vector2 = shot.position
	# 在销毁队列清空前读取最后一帧的实际终点。
	for tick in range(60):
		shot.simulate_tick(1.0 / 60.0)
	check(shot.is_queued_for_deletion(), "寿命结束后弹丸仍在场")
	check(is_equal_approx(shot.position.distance_to(origin), 420.0), "弹丸寿命最后一帧的位移错误")


func check_simultaneous_fire() -> void:
	for side in range(2):
		await start({"health": 1, "ammo": 1}, roster.ControlMode.WASD)
		for slot in range(2):
			var right := (slot + side) % 2
			var tank = current_scene._team_tanks[slot]
			tank.position = Vector2(400 + 40 * right, 324)
			tank.rotation = PI * right
		await physics_frame
		for key in [KEY_ENTER, KEY_SPACE]:
			var event := InputEventKey.new()
			event.physical_keycode = key
			event.pressed = true
			current_scene._unhandled_input(event)
		await physics_frame
		check(current_scene._round_finished and session.match_score == Vector4i.ZERO, "贴脸同时开火未判平")
		for slot in range(2):
			var offset: int = slot * session.MATCH_STATS_PER_TEAM
			check(session.match_stats[offset + 1] == 1 and session.match_stats[offset + 2] == 1,
				"席位 %d 的开火或命中统计错误" % slot)
			check(current_scene._rules.ammo[slot] == 0, "贴脸射击扣弹错误")


func check_empty_ammo() -> void:
	for mode in roster.BOT_MODES:
		await start({"ammo": 1, "health": 10}, mode)
		var tanks: Array = current_scene._team_tanks
		tanks[0].position = Vector2(250, 324)
		tanks[0].rotation = 0.0
		tanks[1].position = Vector2(430, 324)
		tanks[1].rotation = PI
		for tick in range(240):
			await physics_frame
		check(session.match_stats[1] == 1 and current_scene._rules.blocked_fire_attempts[0] == 0,
			"%s 开火次数或空弹请求异常" % roster.CONTROL_NAMES[mode])


func check_hell_ai() -> void:
	await start({"rounds": 2}, roster.ControlMode.AI_HELL)
	var bot = current_scene._bots[0]
	var tank = current_scene._team_tanks[0]
	var enemy = current_scene._team_tanks[1]
	tank.position = Vector2(200, 324)
	tank.rotation = 0.0
	enemy.position = Vector2(400, 324)
	enemy.rotation = PI / 2
	var model = bot._new_model(enemy)
	model.set_suppression(true)
	current_scene._rules.try_fire(tank)
	var shot = get_first_node_in_group("projectiles")
	shot.position = Vector2(310, 324)
	model.predict(tank.global_position, bot._muzzle_distance)
	check(model.replies[0].covered and not model.replies[2].covered, "地狱 AI 未区分已封锁和可逃离的路线")
	var escape: Vector2 = tank.global_position.direction_to(model.aim)
	check(model.denial(tank.global_position, escape, [shot]) > model.denial(tank.global_position, Vector2.RIGHT, [shot]),
		"地狱 AI 未优先封锁剩余退路")
	# 重复呈现停车遇弹后倒车的反应，验证跨局学到的条件概率。
	for sample in range(10):
		enemy.position = Vector2(400, 324)
		enemy.set_drive(0, 0)
		enemy.simulate_tick(0.1)
		model.observe(0.1)
		enemy.set_drive(-1, 0)
		enemy.simulate_tick(0.1)
		model.observe(0.1)
	session.next_round()
	await scene_changed
	await physics_frame
	bot = current_scene._bots[0]
	model = bot._new_model(current_scene._team_tanks[1])
	model.predict(current_scene._team_tanks[0].global_position, bot._muzzle_distance)
	check(model.weights[2] > model.weights[0], "地狱 AI 跨局丢失受压倒车习惯")
	await start({}, roster.ControlMode.WASD)
	check(session.opponent_reactions.is_empty(), "新比赛沿用了上场对手的反应记录")


func check_external_agent() -> void:
	await start({"ammo": 2}, roster.ControlMode.EXTERNAL)
	var ws := WebSocketPeer.new()
	var error := ws.connect_to_url("ws://127.0.0.1:%d" % port)
	var deadline := Time.get_ticks_msec() + 3000
	while ws.get_ready_state() == WebSocketPeer.STATE_CONNECTING and Time.get_ticks_msec() < deadline:
		await process_frame
		ws.poll()
	if error != OK or ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		check(false, "外部 AI 握手失败")
		return
	ws.send_text(JSON.stringify({"type": "hello", "protocol": 1}))
	ws.send_text(JSON.stringify({"type": "claim", "slot": 0}))
	var claimed := false
	while not claimed and Time.get_ticks_msec() < deadline:
		await process_frame
		ws.poll()
		while ws.get_available_packet_count() > 0:
			var message = JSON.parse_string(ws.get_packet().get_string_from_utf8())
			if message.type == "claim_ack":
				claimed = true
	if not claimed:
		check(false, "外部 AI 席位认领失败")
		ws.close()
		return
	current_scene.hud.toggle_guide()
	var control := {"type": "control", "seq": 1, "throttle": 1.0, "fire": true}
	ws.send_text(JSON.stringify(control))
	deadline = Time.get_ticks_msec() + 650
	while Time.get_ticks_msec() < deadline:
		await process_frame
		ws.poll()
		OS.delay_msec(1)
	current_scene.hud.toggle_guide()
	for tick in range(8):
		await physics_frame
	check(session.match_stats[1] == 0 and current_scene._team_tanks[0].get_drive_command() == Vector2.ZERO,
		"恢复游戏后执行了暂停期间的控制")
	control.seq = 2
	ws.send_text(JSON.stringify(control))
	deadline = Time.get_ticks_msec() + 1000
	while session.match_stats[1] == 0 and Time.get_ticks_msec() < deadline:
		ws.poll()
		await physics_frame
	check(session.match_stats[1] == 1, "恢复后无法接收新开火指令")
	ws.close()
