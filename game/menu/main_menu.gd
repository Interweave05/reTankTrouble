extends Control

const SETTINGS_PATH := "user://settings.cfg"
const LanDiscovery := preload("res://network/lan_discovery.gd")
const WALLS := [
	Vector4(42, 40, 240, 40), Vector4(42, 40, 42, 205),
	Vector4(42, 145, 180, 145), Vector4(180, 145, 180, 235),
	Vector4(42, 490, 42, 650), Vector4(42, 650, 236, 650),
	Vector4(42, 570, 192, 570), Vector4(192, 470, 192, 570),
	Vector4(724, 40, 918, 40), Vector4(918, 40, 918, 205),
	Vector4(778, 145, 918, 145), Vector4(778, 145, 778, 235),
	Vector4(918, 490, 918, 650), Vector4(724, 650, 918, 650),
	Vector4(768, 570, 918, 570), Vector4(768, 470, 768, 570),
]

@onready var home: VBoxContainer = %Home
@onready var local_setup: VBoxContainer = %LocalSetup
@onready var match_health: SpinBox = %MatchHealth
@onready var match_rounds: SpinBox = %MatchRounds
@onready var match_map: OptionButton = %MatchMap
@onready var match_density: OptionButton = %MatchDensity
@onready var match_self_damage: CheckButton = %MatchSelfDamage
@onready var lan: VBoxContainer = %Lan
@onready var join_setup: VBoxContainer = %JoinSetup
@onready var room_list: ItemList = %RoomList
@onready var settings: VBoxContainer = %Settings
@onready var address: LineEdit = %Address
@onready var status_label: Label = %Status
@onready var fullscreen: CheckButton = %Fullscreen
@onready var vsync: CheckButton = %Vsync
@onready var settings_status: Label = %SettingsStatus

var _hosting := false
var _room_search := LanDiscovery.new()


func _ready() -> void:
	GameSession.status_changed.connect(_update_status)
	add_child(_room_search)
	_room_search.rooms_changed.connect(_show_rooms)
	match_health.value = GameSession.match_health
	match_rounds.value = GameSession.match_rounds
	match_map.select(1 if GameSession.match_random_maze else 0)
	match_density.select(GameSession.match_map_density)
	match_self_damage.button_pressed = GameSession.match_self_damage
	_update_density_option(match_map.selected)
	match_map.item_selected.connect(_update_density_option)
	%Local.pressed.connect(func(): _show_setup(false))
	%StartLocal.pressed.connect(_start_match)
	%LocalBack.pressed.connect(_return_home)
	%Online.pressed.connect(func(): _show_panel(lan, %Host))
	%Options.pressed.connect(func(): _show_panel(settings, fullscreen))
	%Quit.pressed.connect(func(): get_tree().quit())
	%Host.pressed.connect(func(): _show_setup(true))
	%Join.pressed.connect(_show_join_setup)
	%JoinSelected.pressed.connect(_join_selected_room)
	room_list.item_selected.connect(func(_index: int): _update_join_buttons())
	room_list.item_activated.connect(func(_index: int): _join_selected_room())
	%JoinManual.pressed.connect(_join_manual)
	address.text_submitted.connect(func(_text: String): _join_manual())
	%JoinBack.pressed.connect(_return_home)
	%LanBack.pressed.connect(_return_home)
	%SettingsBack.pressed.connect(_return_home)
	_load_settings()
	fullscreen.toggled.connect(_save_settings)
	vsync.toggled.connect(_save_settings)
	%Online.disabled = OS.has_feature("web")
	%Quit.disabled = OS.has_feature("web")

	if GameSession.status.is_empty():
		_show_panel(home, %Local)
	else:
		_update_status(GameSession.status)
		_show_panel(lan, %Host)


func _draw() -> void:
	for wall: Vector4 in WALLS:
		draw_line(Vector2(wall.x, wall.y), Vector2(wall.z, wall.w), Color("#c9cbc2"), 4.0)
	draw_rect(Rect2(72, 80, 32, 22), Color("#438348"))
	draw_rect(Rect2(103, 88, 12, 5), Color("#438348"))
	draw_rect(Rect2(854, 602, 32, 22), Color("#ab3d33"))
	draw_rect(Rect2(843, 610, 12, 5), Color("#ab3d33"))


func _unhandled_key_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel") and not home.visible:
		_return_home()


func _show_panel(panel: Control, focus: Control) -> void:
	if join_setup.visible and panel != join_setup:
		_room_search.stop()
	home.visible = panel == home
	local_setup.visible = panel == local_setup
	lan.visible = panel == lan
	join_setup.visible = panel == join_setup
	settings.visible = panel == settings
	focus.grab_focus()


func _return_home() -> void:
	if join_setup.visible:
		GameSession.close_room()
		_show_panel(lan, %Join)
		return
	if local_setup.visible and _hosting:
		_show_panel(lan, %Host)
		return
	if lan.visible:
		GameSession.close_room()
	_show_panel(home, %Local)


func _show_setup(hosting: bool) -> void:
	_hosting = hosting
	if hosting:
		GameSession.close_room()
	%SetupTitle.text = "局域网对局设置" if hosting else "本地对局设置"
	%StartLocal.text = "创建房间" if hosting else "开始对战"
	_show_panel(local_setup, %StartLocal)


func _start_match() -> void:
	match_health.apply()
	match_rounds.apply()
	var health := int(match_health.value)
	var rounds := int(match_rounds.value)
	var random_maze := match_map.selected == 1
	var density := match_density.selected
	var self_damage := match_self_damage.button_pressed
	if _hosting:
		if GameSession.host(health, rounds, random_maze, density, self_damage) != OK:
			_show_panel(lan, %Host)
	else:
		GameSession.start_local(health, rounds, random_maze, density, self_damage)


func _update_density_option(map_index: int) -> void:
	match_density.disabled = map_index == 0


func _show_join_setup() -> void:
	GameSession.close_room()
	_show_rooms([])
	_show_panel(join_setup, room_list)
	if _room_search.search_rooms() != OK:
		%DiscoveryStatus.text = "无法启动搜索，可以输入主机 IP 加入。"


func _show_rooms(addresses: Array[String]) -> void:
	var selected := room_list.get_selected_items()
	var previous := room_list.get_item_text(selected[0]) if not selected.is_empty() else ""
	room_list.clear()
	for room_address in addresses:
		var index := room_list.add_item(room_address)
		if room_address == previous:
			room_list.select(index)
	if not addresses.is_empty() and room_list.get_selected_items().is_empty():
		room_list.select(0)
	%DiscoveryStatus.text = "正在搜索局域网房间…" if addresses.is_empty() else "找到 %d 个可加入的房间" % addresses.size()
	_update_join_buttons()


func _join_selected_room() -> void:
	var selected := room_list.get_selected_items()
	if not selected.is_empty() and not GameSession.is_online():
		GameSession.join(room_list.get_item_text(selected[0]))


func _join_manual() -> void:
	if not GameSession.is_online():
		GameSession.join(address.text.strip_edges())


func _update_join_buttons() -> void:
	var busy := GameSession.is_online()
	%JoinSelected.disabled = busy or room_list.get_selected_items().is_empty()
	%JoinManual.disabled = busy


func _update_status(message: String) -> void:
	status_label.text = message
	%JoinStatus.text = message
	_update_join_buttons()


func _load_settings() -> void:
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
	fullscreen.button_pressed = config.get_value("display", "fullscreen", false)
	vsync.button_pressed = config.get_value("display", "vsync", true)
	_apply_settings()


func _save_settings(_pressed: bool) -> void:
	_apply_settings()
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
	config.set_value("display", "fullscreen", fullscreen.button_pressed)
	config.set_value("display", "vsync", vsync.button_pressed)
	var error := config.save(SETTINGS_PATH)
	settings_status.text = "设置已保存。" if error == OK else "当前设置已应用，但无法保存。"


func _apply_settings() -> void:
	if DisplayServer.get_name() == "headless":
		return
	var mode := DisplayServer.WINDOW_MODE_FULLSCREEN if fullscreen.button_pressed else DisplayServer.WINDOW_MODE_WINDOWED
	if DisplayServer.window_get_mode() != mode:
		DisplayServer.window_set_mode(mode)
	var sync_mode := DisplayServer.VSYNC_ENABLED if vsync.button_pressed else DisplayServer.VSYNC_DISABLED
	DisplayServer.window_set_vsync_mode(sync_mode)
