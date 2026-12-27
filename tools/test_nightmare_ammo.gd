extends SceneTree

const FIRST_SEED := 5100
const MAPS := 6
const SECONDS := 45
const AMMO := 3


func _initialize() -> void:
	var socket := TCPServer.new()
	if socket.listen(0, "127.0.0.1") != OK:
		quit(2)
		return
	OS.set_environment("TANK_AGENT_BIND", "127.0.0.1")
	OS.set_environment("TANK_AGENT_PORT", str(socket.get_local_port()))
	socket.stop()
	run.call_deferred()


func run() -> void:
	var session = root.get_node("GameSession")
	var roster = load("res://arena/local_roster.gd")
	var mode: int = roster.ControlMode.AI_NIGHTMARE
	var draws := 0
	var shots := 0
	var hits := 0
	var errors := 0
	for index in range(MAPS):
		var map_seed := FIRST_SEED + index
		var settings := {
			"health": 3, "rounds": 1, "seconds": SECONDS, "ammo": AMMO, "cooldown": 0.35,
			"random_maze": true, "map_seed": map_seed, "map_density": index % 3,
		}
		session.start_configured(settings, PackedInt32Array([mode, mode, 0, 0]), roster.default_teams())
		await scene_changed
		for side in range(2):
			current_scene._bots[side]._rng.seed = 2 * map_seed + side
		await physics_frame
		for tick in range(SECONDS * Engine.physics_ticks_per_second):
			await physics_frame
			if current_scene._round_finished:
				break
		var rules = current_scene._rules
		var stats: PackedFloat32Array = session.match_stats
		var fired := 0
		var landed := 0
		for side in range(2):
			var start: int = side * session.MATCH_STATS_PER_TEAM
			var count := int(stats[start + 1])
			fired += count
			landed += int(stats[start + 2])
			if count > AMMO or count + rules.ammo[side] != AMMO or rules.blocked_fire_attempts[side] != 0:
				errors += 1
		var draw: bool = session.match_score[0] + session.match_score[1] == 0
		draws += int(draw)
		hits += landed
		shots += fired
		if not current_scene._round_finished or fired == 0 or (draw and current_scene._seconds_left == 0):
			errors += 1
		print("种子 %d：%s，命中 %d/%d" % [map_seed, "平局" if draw else "决胜", landed, fired])
	# 共享帧预算会改变镜像细节。检查整批表现，不固定单张地图的胜方。
	print("平局 %d/%d，命中 %d/%d，异常 %d" % [draws, MAPS, hits, shots, errors])
	quit(1 if errors > 0 or draws * 2 >= MAPS or hits * 4 < shots * 3 else 0)
