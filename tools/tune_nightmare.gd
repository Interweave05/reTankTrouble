extends SceneTree

var options := {"pairs": 6, "trials": 10, "seconds": 30, "seed": 1820}
var apply := false
var rng := RandomNumberGenerator.new()
var search
var session
var roster


func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg == "--apply":
			apply = true
			continue
		var parts := arg.trim_prefix("--").split("=", true, 1)
		if parts.size() != 2 or not options.has(parts[0]) or not parts[1].is_valid_int() or int(parts[1]) <= 0:
			printerr("参数错误 ", arg, "，请使用 --pairs=N --trials=N --seconds=N --seed=N [--apply]")
			quit(2)
			return
		options[parts[0]] = int(parts[1])
	var socket := TCPServer.new()
	if socket.listen(0, "127.0.0.1") != OK:
		quit(2)
		return
	OS.set_environment("TANK_AGENT_BIND", "127.0.0.1")
	OS.set_environment("TANK_AGENT_PORT", str(socket.get_local_port()))
	socket.stop()
	run.call_deferred()


func run() -> void:
	session = root.get_node("GameSession")
	roster = load("res://arena/local_roster.gd")
	search = load("res://arena/nightmare_search.gd")
	rng.seed = options.seed
	var baseline: Dictionary = search.load_weights()
	var best := baseline
	var record := await evaluate("基准", best, options.seed)
	for trial in range(options.trials):
		var candidate := best.duplicate()
		var radius := lerpf(0.42, 0.1, float(trial) / maxi(1, options.trials - 1))
		for key in search.LIMITS:
			var bounds: Vector2 = search.LIMITS[key]
			var value: float = best[key] + rng.randf_range(-radius, radius)
			candidate[key] = clampf(snappedf(value, 0.001), bounds.x, bounds.y)
		var result := await evaluate("候选 %d" % (trial + 1), candidate, options.seed)
		if improved(result, record):
			best = candidate
			record = result
	if best == baseline:
		print("搜索未超过基准，保留原参数。")
		quit()
		return
	var holdout: int = options.seed + options.pairs
	var reference := await evaluate("复核基准", baseline, holdout)
	var final_result := await evaluate("复核候选", best, holdout)
	if not improved(final_result, reference):
		print("复核未通过，保留原参数。")
	elif not apply:
		print("复核通过。加 --apply 运行可自动保存通过复核的参数。")
	elif not save_profile(best):
		printerr("参数写入失败")
		quit(1)
		return
	else:
		print("已保存 ", ProjectSettings.globalize_path(search.PROFILE))
	quit()


func improved(candidate: Dictionary, baseline: Dictionary) -> bool:
	return (
		candidate.wins >= baseline.wins and candidate.losses <= baseline.losses
		and candidate.mirror_silent <= baseline.mirror_silent
		and candidate.mirror_draws <= baseline.mirror_draws
		and candidate.score > baseline.score
	)


func evaluate(label: String, weights: Dictionary, first_seed: int) -> Dictionary:
	var result := {
		"wins": 0, "losses": 0, "timeouts": 0, "hp_diff": 0, "score": 0.0,
		"mirror_draws": 0, "mirror_silent": 0, "mirror_hits": 0, "mirror_reversals_per_second": 0.0,
	}
	for pair in range(options.pairs):
		for slot in range(2):
			var modes := PackedInt32Array([roster.ControlMode.AI_CRAZY, roster.ControlMode.AI_CRAZY, 0, 0])
			modes[slot] = roster.ControlMode.AI_NIGHTMARE
			session.start_local(3, 1, true, pair % 3, true, modes, roster.default_teams())
			session.maze_seed = first_seed + pair
			await scene_changed
			current_scene._bots[slot].weights = weights
			for side in range(2):
				current_scene._bots[side]._rng.seed = 2 * session.maze_seed + side
			await physics_frame
			for tick in range(options.seconds * Engine.physics_ticks_per_second):
				await physics_frame
				if current_scene._round_finished:
					break
			if not current_scene._round_finished:
				result.timeouts += 1
			result.wins += session.match_score[slot]
			result.losses += session.match_score[1 - slot]
			var cars: Array = current_scene._team_tanks
			result.hp_diff += cars[slot].health - cars[1 - slot].health
		await evaluate_mirror(weights, first_seed + pair, pair, result)
	result.mirror_reversals_per_second /= options.pairs
	# 血差每图 ±6，镜像分每图 -8 到 +6，保证净胜场优先。
	var mirror_score: float = result.mirror_hits - 3 * result.mirror_draws - 3 * result.mirror_silent
	var rate: float = result.mirror_reversals_per_second
	mirror_score -= 2.0 * rate / (1.0 + rate) * options.pairs
	result.score = (result.wins - result.losses) * (26 * options.pairs + 1) + result.hp_diff + mirror_score
	print(label, " ", result, " ", weights)
	return result


func evaluate_mirror(weights: Dictionary, map_seed: int, pair: int, result: Dictionary) -> void:
	var mode: int = roster.ControlMode.AI_NIGHTMARE
	var settings := {
		"health": 3, "rounds": 1, "random_maze": true, "map_density": pair % 3,
		"ammo": 10, "cooldown": 0.35 if pair % 2 == 0 else 2.0,
	}
	session.start_configured(settings, PackedInt32Array([mode, mode, 0, 0]), roster.default_teams())
	session.maze_seed = map_seed
	await scene_changed
	for side in range(2):
		current_scene._bots[side].weights = weights
		current_scene._bots[side]._rng.seed = 2 * map_seed + side
	var last := Vector2.ZERO
	var reversals := 0
	var ticks := 0
	await physics_frame
	for tick in range(options.seconds * Engine.physics_ticks_per_second):
		await physics_frame
		ticks += 1
		for side in range(2):
			var throttle: float = current_scene._team_tanks[side].get_drive_command().x
			if throttle * last[side] < 0.0:
				reversals += 1
			last[side] = throttle
		if current_scene._round_finished:
			break
	var stride: int = session.MATCH_STATS_PER_TEAM
	var stats: PackedFloat32Array = session.match_stats
	if session.match_score[0] + session.match_score[1] == 0:
		result.mirror_draws += 1
	if stats[1] + stats[stride + 1] == 0:
		result.mirror_silent += 1
	result.mirror_hits += int(stats[2] + stats[stride + 2])
	result.mirror_reversals_per_second += float(reversals * Engine.physics_ticks_per_second) / (2 * ticks)


func save_profile(weights: Dictionary) -> bool:
	var path := ProjectSettings.globalize_path(search.PROFILE)
	var temp := path + ".%d.tmp" % OS.get_process_id()
	var file := FileAccess.open(temp, FileAccess.WRITE)
	if file == null:
		return false
	var payload := JSON.stringify(weights, "", true, true)
	file.store_string(payload)
	file.close()
	if FileAccess.get_file_as_string(temp) == payload and DirAccess.rename_absolute(temp, path) == OK:
		return true
	DirAccess.remove_absolute(temp)
	return false
