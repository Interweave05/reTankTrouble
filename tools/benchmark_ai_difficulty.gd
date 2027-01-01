extends SceneTree

const FIRST_SEED := 5200
const MAPS := 6
const SECONDS := 45
const MAP_TYPES := ["open", "maze"]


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
	var first_seed := FIRST_SEED
	var requested_seed := OS.get_environment("AI_BENCHMARK_FIRST_SEED")
	if requested_seed.is_valid_int():
		first_seed = clampi(int(requested_seed), 1, 2147483647 - MAPS)
	var map_count := MAPS
	var requested_count := OS.get_environment("AI_BENCHMARK_MAPS")
	if not requested_count.is_empty():
		map_count = clampi(int(requested_count), 1, MAPS)
	var selected_maps := MAP_TYPES
	var requested_map := OS.get_environment("AI_BENCHMARK_MAP")
	if requested_map in MAP_TYPES:
		selected_maps = [requested_map]
	var requested_pair := OS.get_environment("AI_BENCHMARK_PAIR")
	var ammo := OS.get_environment("AI_BENCHMARK_AMMO")
	var cooldown := OS.get_environment("AI_BENCHMARK_COOLDOWN")
	var failures := 0
	var total_rounds := 0
	var mode_values: Array = roster.BOT_MODES
	var names: Array[String] = []
	for value in mode_values:
		names.append(roster.ControlMode.find_key(value))
	for map_type in selected_maps:
		for left in range(mode_values.size()):
			for right in range(left + 1, mode_values.size()):
				if not requested_pair.is_empty() and requested_pair != "%s:%s" % [names[left], names[right]]:
					continue
				var wins := [0, 0]
				var draws := 0
				var fired := [0, 0]
				var hits := [0, 0]
				var finish_seconds := 0.0
				var rounds := 0
				for map_index in range(map_count):
					var map_seed := first_seed + map_index
					for swap in range(2):
						var modes := PackedInt32Array([mode_values[left], mode_values[right], 0, 0])
						if swap == 1:
							modes = PackedInt32Array([mode_values[right], mode_values[left], 0, 0])
						var settings := {
							"health": 3, "rounds": 1, "seconds": SECONDS,
							"random_maze": map_type == "maze", "open_field": map_type == "open",
							"map_seed": map_seed, "map_density": map_index % 3,
						}
						if ammo.is_valid_int():
							settings.ammo = int(ammo)
						if cooldown.is_valid_float():
							settings.cooldown = float(cooldown)
						session.start_configured(settings, modes, roster.default_teams())
						session.maze_seed = map_seed
						await scene_changed
						for side in range(2):
							current_scene._bots[side]._rng.seed = 2 * map_seed + side
						await physics_frame
						for tick in range(SECONDS * Engine.physics_ticks_per_second):
							await physics_frame
							if current_scene._round_finished:
								break
						var blocked: PackedInt32Array = current_scene._rules.blocked_fire_attempts
						if not current_scene._round_finished or blocked[0] > 0 or blocked[1] > 0:
							printerr("未完成结算或空弹开火：%s %d swap=%d" % [map_type, map_seed, swap])
							failures += 1
						var winner := -1
						if session.match_score[0] > session.match_score[1]:
							winner = 0
						elif session.match_score[1] > session.match_score[0]:
							winner = 1
						if winner < 0:
							draws += 1
						else:
							var left_slot := 0 if swap == 0 else 1
							var winner_mode := 0 if winner == left_slot else 1
							wins[winner_mode] += 1
						var stride: int = session.MATCH_STATS_PER_TEAM
						var stats: PackedFloat32Array = session.match_stats
						fired[0] += int(stats[1 if swap == 0 else stride + 1])
						fired[1] += int(stats[stride + 1 if swap == 0 else 1])
						hits[0] += int(stats[2 if swap == 0 else stride + 2])
						hits[1] += int(stats[stride + 2 if swap == 0 else 2])
						finish_seconds += SECONDS - current_scene._seconds_left
						rounds += 1
						total_rounds += 1
				print("%s %s vs %s: wins=%d/%d draws=%d fired=%d/%d hits=%d/%d avg_end=%.1fs" % [
					map_type, names[left], names[right], wins[0], wins[1], draws,
					fired[0], fired[1], hits[0], hits[1], finish_seconds / rounds])
	print("seed=%d rounds=%d failures=%d" % [first_seed, total_rounds, failures])
	quit(1 if failures > 0 or total_rounds == 0 else 0)
