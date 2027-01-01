extends RefCounted

enum ControlMode { EMPTY, AI, WASD, ARROWS, MOUSE, IJKL, EXTERNAL, RL, AI_EASY, AI_HARD, AI_CRAZY, AI_NIGHTMARE, AI_HELL }

const BOT_MODES := [ControlMode.AI_EASY, ControlMode.AI, ControlMode.AI_HARD, ControlMode.AI_CRAZY, ControlMode.AI_NIGHTMARE, ControlMode.AI_HELL]

const TEAM_NAMES := ["绿方", "红方", "黄方", "蓝方"]
const ALLIANCE_NAMES := ["A队", "B队", "C队", "D队"]
const ALLIANCE_COLORS := [Color("#3b6e3b"), Color("#9c3629"), Color("#805500"), Color("#205e8d")]
const DISPLAY_ORDER := [1, 2, 3, 0]
const HULL_COLORS := [Color("#438348"), Color("#ab3d33"), Color("#d6a52d"), Color("#3984bd")]
const TEXT_COLORS := [Color("#3b6e3b"), Color("#9c3629"), Color("#805500"), Color("#205e8d")]
const DEFAULT_CONTROLS := [ControlMode.WASD, ControlMode.AI, ControlMode.EMPTY, ControlMode.EMPTY]
const DEFAULT_REMOTE_CONTROLS := [ControlMode.WASD, ControlMode.WASD, ControlMode.WASD, ControlMode.WASD]
const PREFERRED_CONTROLS := [ControlMode.WASD, ControlMode.ARROWS, ControlMode.MOUSE, ControlMode.IJKL]
const PLAYER_MODES := [ControlMode.WASD, ControlMode.ARROWS, ControlMode.MOUSE, ControlMode.IJKL]
const CONTROL_NAMES := ["空位", "普通 AI", "WASD + 空格", "方向键 + 回车", "鼠标跟随", "IJKL + O", "外部 AI", "强化学习", "简单 AI", "困难 AI", "疯狂 AI", "噩梦 AI", "地狱 AI"]
const CONTROL_GUIDES := [
	"", "普通 AI，预判射击、保持距离并躲避来弹。", "W/S 前进和后退，A/D 转向，空格开火。",
	"↑/↓ 前进和后退，←/→ 转向，回车开火。",
	"按住左键跟随鼠标，左键加 Shift 倒退，右键开火。",
	"I/K 前进和后退，J/L 转向，O 开火。",
	"通过本地 WebSocket 接口接入外部程序控制。",
	"通过仅限本机的原始 TCP 接口接收完整状态并进行强化学习训练。",
	"简单 AI，追击并直接瞄准目标。",
	"困难 AI，主动规避、战术换位并尝试一次反弹射击。",
	"疯狂 AI，优先抢占射位，预判反弹并在闪避中反击。",
	"噩梦 AI，预判攻防、探头诱射、反弹封路并协同包夹。",
	"地狱 AI，推演双方攻防，学习对手的闪避习惯，用连续炮火封锁退路。",
]
const KEY_BINDINGS := {
	ControlMode.WASD: [KEY_W, KEY_S, KEY_A, KEY_D, KEY_SPACE],
	ControlMode.ARROWS: [KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_ENTER],
	ControlMode.IJKL: [KEY_I, KEY_K, KEY_J, KEY_L, KEY_O],
}


static func default_teams() -> PackedInt32Array:
	return PackedInt32Array([0, 1, 2, 3])


static func player_count(controls: PackedInt32Array) -> int:
	var count := 0
	for mode in controls:
		if is_player_mode(mode):
			count += 1
	return count


static func team_selection_error(
	controls: PackedInt32Array, teams: PackedInt32Array, remote := false,
) -> String:
	var message := selection_error(controls, remote)
	if remote and controls.has(ControlMode.RL):
		return "强化学习只支持本地游戏。"
	if not message.is_empty():
		return message
	if remote and player_count(controls) == 0:
		return "远程房间至少需要一个玩家席位。"
	if teams.size() != TEAM_NAMES.size():
		return "请选择四个角色所属的队伍。"
	for team in teams:
		if team < 0 or team >= ALLIANCE_NAMES.size():
			return "请选择有效的队伍。"
	var occupied_teams := 0
	for size in team_sizes(controls, teams):
		if size > 0:
			occupied_teams += 1
	return "至少需要两个有参赛角色的队伍。" if occupied_teams < 2 else ""


static func team_sizes(controls: PackedInt32Array, teams: PackedInt32Array) -> PackedInt32Array:
	var sizes := PackedInt32Array([0, 0, 0, 0])
	for slot in range(controls.size()):
		if controls[slot] != ControlMode.EMPTY:
			sizes[teams[slot]] += 1
	return sizes


static func selection_error(controls: PackedInt32Array, remote := false) -> String:
	if controls.size() != TEAM_NAMES.size():
		return "请选择四个席位的类型。"
	var players := 0
	var used_controls: Array[int] = []
	for mode in controls:
		if mode == ControlMode.EMPTY:
			continue
		if mode < ControlMode.AI or mode >= CONTROL_NAMES.size():
			return "请选择有效的操作方式。"
		players += 1
		if remote or not is_human_mode(mode):
			continue
		if used_controls.has(mode):
			return "玩家的操作方式重复，请为每位玩家选择不同操作。"
		used_controls.append(mode)
	return "至少需要两个参赛角色。" if players < 2 else ""


static func is_player_mode(mode: int) -> bool:
	return PLAYER_MODES.has(mode) or mode == ControlMode.EXTERNAL or mode == ControlMode.RL


static func is_human_mode(mode: int) -> bool:
	return PLAYER_MODES.has(mode)
