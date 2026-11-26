extends CanvasLayer

signal next_round_requested

@onready var guide: Panel = $Guide
@onready var _advance: Button = $RoundResult/Card/Advance


func _ready() -> void:
	get_viewport().size_changed.connect(_center_hud)
	_center_hud()
	$Help.pressed.connect(toggle_guide)
	$Guide/Close.pressed.connect(toggle_guide)
	_advance.pressed.connect(func(): next_round_requested.emit())


func _center_hud() -> void:
	var viewport_size := get_viewport().get_visible_rect().size
	offset = (viewport_size - Vector2(get_window().content_scale_size)) * 0.5


func set_context(online: bool, host: bool, address: String) -> void:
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


func show_round_result(result: String, online: bool, series_finished: bool) -> void:
	set_status(result)
	$RoundResult/Card/Title.text = result
	var action := "重赛" if series_finished else "下一局"
	_advance.text = "%s（R）" % action
	if online:
		_advance.text = "同意%s（R）" % action
	elif series_finished:
		$RoundResult/Card/Detail.text = "按 Esc 返回主菜单"
	$RoundResult.show()


func set_round_countdown(seconds: int) -> void:
	$RoundResult/Card/Detail.text = "%d 秒后进入下一局" % maxi(1, seconds)


func set_next_round_votes(host: bool, guest: bool, is_host: bool) -> void:
	var red := "已同意" if guest else "待确认"
	var green := "已同意" if host else "待确认"
	$RoundResult/Card/Detail.text = "红方 %s     ·     绿方 %s" % [red, green]
	var own_vote := host if is_host else guest
	if own_vote:
		_advance.disabled = true
		_advance.text = "即将开始" if host and guest else "等待对方确认"


func guide_is_open() -> bool:
	return guide.visible


func toggle_guide() -> void:
	guide.visible = not guide.visible
