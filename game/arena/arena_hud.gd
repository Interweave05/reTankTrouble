extends CanvasLayer

signal next_round_requested

@onready var guide: Panel = $Guide
@onready var _advance: Button = $RoundResult/Card/Advance
@onready var _card: Panel = $RoundResult/Card
@onready var _summary: GridContainer = $RoundResult/Card/Summary
@onready var _vote_status: RichTextLabel = $RoundResult/Card/VoteStatus
@onready var _green_text_color: Color = $Scoreboard/GreenName.get_theme_color("font_color")
@onready var _red_text_color: Color = $Scoreboard/RedName.get_theme_color("font_color")

var _online_match := false
var _series_finished := false


func _ready() -> void:
	get_viewport().size_changed.connect(_center_hud)
	_center_hud()
	$Help.pressed.connect(toggle_guide)
	$Guide/Close.pressed.connect(toggle_guide)
	_advance.pressed.connect(func(): next_round_requested.emit())
	_build_summary_table()


func _center_hud() -> void:
	var viewport_size := get_viewport().get_visible_rect().size
	offset = (viewport_size - Vector2(get_window().content_scale_size)) * 0.5


func set_context(online: bool, host: bool, address: String) -> void:
	_online_match = online
	if online and host:
		$HostAddress.text = "主机 IP   " + address
		$HostAddress.show()
	var controls := "绿方：W / S 前进和后退，A / D 转向，空格开火。\n红方：↑ / ↓ 前进和后退，← / → 转向，回车开火。"
	var advance := "R    下一局或重赛"
	if online:
		var team := "绿方" if host else "红方"
		controls = "你操控%s。\nW / S 前进和后退，A / D 转向，空格开火。" % team
		advance = "R    确认下一局或重赛（双方均需确认）"
	$Guide/Body.text = controls + "\n\n" + advance + "\nEsc    关闭指南或返回主菜单\nF1    打开或关闭操作指南"


func set_health(green_health: int, green_max: int, red_health: int, red_max: int) -> void:
	$Scoreboard/RedHealth.text = "血量  %d / %d" % [red_health, red_max]
	$Scoreboard/GreenHealth.text = "血量  %d / %d" % [green_health, green_max]


func set_score(score: Vector2i, current_round: int, total_rounds: int) -> void:
	$Scoreboard/RedScore.text = str(score.y)
	$Scoreboard/GreenScore.text = str(score.x)
	$Scoreboard/Round.text = "第 %d / %d 局" % [current_round, total_rounds]


func set_status(message: String) -> void:
	$Scoreboard/Status.text = message


func show_round_result(
	result: String, online: bool, series_finished: bool,
	score: Vector2i, stats: PackedFloat32Array,
) -> void:
	_series_finished = series_finished
	set_status(result)
	$RoundResult/Card/Title.text = _color_team_names(result)
	var action := "重赛" if series_finished else "下一局"
	_advance.text = "%s（R）" % action
	_advance.disabled = false
	_vote_status.hide()
	_summary.visible = series_finished
	if online:
		$RoundResult/Card/Detail.text = _color_team_names("绿方 待确认   ·   红方 待确认")
		_advance.text = "同意%s（R）" % action
	elif series_finished:
		var score_text := "总比分   绿方 %d : %d 红方" % [score.x, score.y]
		$RoundResult/Card/Detail.text = _color_team_names(score_text)
	if series_finished:
		_set_summary_layout()
		_fill_summary_table(stats)
	else:
		_set_round_layout()
	$RoundResult.show()


func _color_team_names(message: String) -> String:
	var green_name := "[color=#%s]绿方[/color]" % _green_text_color.to_html(false)
	var red_name := "[color=#%s]红方[/color]" % _red_text_color.to_html(false)
	return message.replace("绿方", green_name).replace("红方", red_name)


func _set_summary_layout() -> void:
	_card.offset_left = -290.0
	_card.offset_top = -220.0
	_card.offset_right = 290.0
	_card.offset_bottom = 220.0
	$RoundResult/Card/Title.position = Vector2(24, 15)
	$RoundResult/Card/Title.size = Vector2(532, 42)
	$RoundResult/Card/Detail.position = Vector2(24, 58)
	$RoundResult/Card/Detail.size = Vector2(532, 24)
	_vote_status.position = Vector2(24, 83)
	_vote_status.size = Vector2(532, 22)
	_summary.position = Vector2(32, 112)
	_summary.size = Vector2(516, 220)
	_advance.position = Vector2(130, 360)
	_advance.size = Vector2(320, 42)


func _set_round_layout() -> void:
	_card.offset_left = -192.0
	_card.offset_top = -84.0
	_card.offset_right = 192.0
	_card.offset_bottom = 84.0
	$RoundResult/Card/Title.position = Vector2(22, 18)
	$RoundResult/Card/Title.size = Vector2(340, 42)
	$RoundResult/Card/Detail.position = Vector2(22, 62)
	$RoundResult/Card/Detail.size = Vector2(340, 31)
	_advance.position = Vector2(72, 106)
	_advance.size = Vector2(240, 40)


func _build_summary_table() -> void:
	var rows := [
		["统计项目", "绿方", "红方"],
		["移动距离", "", ""],
		["发射弹丸", "", ""],
		["命中弹丸", "", ""],
		["命中率", "", ""],
		["造成伤害", "", ""],
		["墙面反弹", "", ""],
	]
	for row_index in range(rows.size()):
		for column_index in range(3):
			var cell := Label.new()
			cell.text = rows[row_index][column_index]
			cell.custom_minimum_size = Vector2(0, 28)
			cell.horizontal_alignment = (
				HORIZONTAL_ALIGNMENT_LEFT if column_index == 0 else HORIZONTAL_ALIGNMENT_CENTER
			)
			cell.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
			cell.add_theme_font_size_override("font_size", 16 if row_index == 0 else 15)
			var text_color := Color("#30342d")
			if row_index == 0:
				match column_index:
					1:
						text_color = _green_text_color
					2:
						text_color = _red_text_color
					_:
						text_color = Color("#263b28")
			cell.add_theme_color_override("font_color", text_color)
			_summary.add_child(cell)


func _fill_summary_table(stats: PackedFloat32Array) -> void:
	if stats.size() != 10:
		stats = PackedFloat32Array()
		stats.resize(10)
		stats.fill(0.0)
	var rows: Array[Array] = [
		[_format_distance(stats[0]), _format_distance(stats[5])],
		[str(roundi(stats[1])), str(roundi(stats[6]))],
		[str(roundi(stats[2])), str(roundi(stats[7]))],
		[_format_accuracy(stats[2], stats[1]), _format_accuracy(stats[7], stats[6])],
		[str(roundi(stats[3])), str(roundi(stats[8]))],
		[str(roundi(stats[4])), str(roundi(stats[9]))],
	]
	for row_index in range(rows.size()):
		for column_index in range(2):
			var cell: Label = _summary.get_child((row_index + 1) * 3 + column_index + 1)
			cell.text = rows[row_index][column_index]


func _format_distance(distance: float) -> String:
	return "%.1f px" % distance


func _format_accuracy(hits: float, shots: float) -> String:
	var accuracy := 0.0 if shots == 0.0 else hits / shots * 100.0
	return "%d%%" % roundi(accuracy)


func set_round_countdown(seconds: int) -> void:
	if _online_match:
		return
	$RoundResult/Card/Detail.text = "%d 秒后进入下一局" % maxi(1, seconds)


func set_next_round_votes(host: bool, guest: bool, is_host: bool) -> void:
	var green_status := "已确认" if host else "待确认"
	var red_status := "已确认" if guest else "待确认"
	var votes := _color_team_names("绿方 %s   ·   红方 %s" % [green_status, red_status])
	if _series_finished:
		_vote_status.text = "重赛确认   ·   " + votes
		_vote_status.show()
	else:
		$RoundResult/Card/Detail.text = votes
	var own_vote := host if is_host else guest
	if own_vote:
		_advance.disabled = true
		_advance.text = "即将开始" if host and guest else "等待对方确认"


func guide_is_open() -> bool:
	return guide.visible


func toggle_guide() -> void:
	guide.visible = not guide.visible
