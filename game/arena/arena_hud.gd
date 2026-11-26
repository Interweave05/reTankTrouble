extends CanvasLayer

@onready var guide: Panel = $Guide


func _ready() -> void:
	$Help.pressed.connect(toggle_guide)
	$Guide/Close.pressed.connect(toggle_guide)


func set_context(online: bool, host: bool, address: String) -> void:
	if online and host:
		$HostAddress.text = "主机 IP   " + address
		$HostAddress.show()
	var controls := "绿方：W / S 前进和后退，A / D 转向，空格开火。\n红方：↑ / ↓ 前进和后退，← / → 转向，回车开火。"
	var advance := "R    下一局或重赛"
	if online:
		var team := "绿方" if host else "红方"
		controls = "你操控%s。\nW / S 前进和后退，A / D 转向，空格开火。" % team
		advance = "R    下一局或重赛（仅主机）"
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


func guide_is_open() -> bool:
	return guide.visible


func toggle_guide() -> void:
	guide.visible = not guide.visible
