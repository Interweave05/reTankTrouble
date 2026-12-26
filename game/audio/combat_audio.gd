extends Node2D

const FIRE_STREAM := preload("res://audio/sfx/tank_fire.wav")
const EXPLOSION_STREAM := preload("res://audio/sfx/tank_explosion.wav")
const VOICE_COUNT := 4
const FIRE_PITCH_OFFSETS := [-0.025, -0.008, 0.008, 0.025]
const MAX_AUDIBLE_DISTANCE := 1200.0

var _fire_players: Array[AudioStreamPlayer2D] = []
var _explosion_players: Array[AudioStreamPlayer2D] = []
var _fire_voice := 0
var _explosion_voice := 0


func _ready() -> void:
	if DisplayServer.get_name() == "headless":
		return
	_fire_players = _create_voice_pool("FireVoice", FIRE_STREAM, -7.0)
	_explosion_players = _create_voice_pool("ExplosionVoice", EXPLOSION_STREAM, -3.0)


func play_fire(at: Vector2, slot: int = -1) -> void:
	if _fire_players.is_empty():
		return
	var player := _next_player(_fire_players, _fire_voice)
	_fire_voice = (_fire_voice + 1) % _fire_players.size()
	player.global_position = at
	var slot_offset := 0.0
	if slot >= 0 and slot < FIRE_PITCH_OFFSETS.size():
		slot_offset = FIRE_PITCH_OFFSETS[slot]
	player.pitch_scale = clampf(1.0 + slot_offset + randf_range(-0.012, 0.012), 0.92, 1.08)
	player.play()


func play_explosion(at: Vector2) -> void:
	if _explosion_players.is_empty():
		return
	var player := _next_player(_explosion_players, _explosion_voice)
	_explosion_voice = (_explosion_voice + 1) % _explosion_players.size()
	player.global_position = at
	player.pitch_scale = randf_range(0.965, 1.025)
	player.play()


func _create_voice_pool(prefix: String, stream: AudioStream, volume_db: float) -> Array[AudioStreamPlayer2D]:
	var players: Array[AudioStreamPlayer2D] = []
	for index in range(VOICE_COUNT):
		var player := AudioStreamPlayer2D.new()
		player.name = "%s%d" % [prefix, index + 1]
		player.stream = stream
		player.volume_db = volume_db
		player.max_distance = MAX_AUDIBLE_DISTANCE
		add_child(player)
		players.append(player)
	return players


func _next_player(players: Array[AudioStreamPlayer2D], index: int) -> AudioStreamPlayer2D:
	return players[index % players.size()]
