# 强化学习本地 TCP 接口

《坦克动动荡》提供一套独立于外部 AI WebSocket 的本机训练接口。训练程序通过原始 TCP 连接获取完整的结构化游戏状态，并提交坦克油门、转向和开火命令。服务端不计算奖励、终止信号、折扣或训练样本，这些内容全部由外部强化学习程序根据收到的游戏事实自行处理。

## 启用步骤

1. 从主菜单右下角进入独立「强化学习」界面，将一个或多个角色设为强化学习，其余角色可以保留为玩家、AI 或空位。
2. 开始对局。游戏默认监听 `127.0.0.1:27045`，只接受本机连接。
3. PPO 读取 `available_slots` 和 `training_config.alliances`，选定一支训练队伍。
4. PPO 使用一条 TCP 连接认领固定步进并发送同队联合动作。原始客户端也可以逐席位认领并发送实时 `control`。

普通本地对局和远程联机都不会暴露该 TCP 席位。监听器只会在从独立 RL 入口启动且实际包含强化学习席位时创建并启动。RL 界面提供 1× 到 64× 的训练速度上限，`welcome.time_scale` 与 `observation.time_scale` 报告当前设置。实时控制模式按 `state_hz` 定期上报，固定步进模式在动作完成后上报。

`welcome.training_config` 会提供本地 RL 对局的并行局数、四个角色的控制模式、队伍、血量、地图设置、训练倍率和每车每局的备弹数 `ammo_per_tank`。Python PPO 训练入口根据当前对局设置启动额外的 headless Godot 对局，并通过独立端口连接。并行总数可在游戏界面选择 1、2、4、8 或 16，第一局仍由当前游戏窗口显示。后台副本中的玩家控制席位会由内置 AI 接替。直接使用本 TCP 协议的其他客户端可以忽略 `training_config`。

## 传输格式

每条消息由以下两部分组成：

1. 4 字节无符号大端整数，表示 JSON 正文字节数。
2. UTF-8 编码的 JSON 对象正文。

单条客户端消息最大 64 KiB。服务端状态包含完整比赛信息，正文通常大于 64 KiB 上限，但该上限只限制客户端发往服务端的消息。端口可以通过启动游戏前设置 `TANK_RL_PORT` 环境变量修改，监听地址固定为回环地址。

## 连接与席位

连接建立后，服务端立即发送：

```json
{
  "type": "welcome",
  "protocol": 1,
  "encoding": "length_prefixed_utf8_json",
  "frame_prefix_bytes": 4,
  "fixed_step_ticks": 4,
  "available_slots": [0, 2],
  "match_id": "1764211200-123456789-42",
  "state_hz": 60.0,
  "max_state_hz": 120.0,
  "frame_hz": 10.0,
  "time_scale": 8.0,
  "training_round": 1,
  "target_rounds": 0,
  "max_frame_hz": 20.0,
  "control_rate_hz": 240,
  "control_timeout_ms": 500
}
```

`available_slots` 中的编号与竞技场席位一致：`0` 为绿方、`1` 为红方、`2` 为黄方、`3` 为蓝方。对局切换、席位变化或已有连接断开时，服务端会发送：

```json
{
  "type": "available_slots_changed",
  "available_slots": [0],
  "match_id": "1764211200-123456789-42"
}
```

认领一个席位：

```json
{"type":"claim","slot":0}
```

成功返回：

```json
{
  "type": "claim_ack",
  "protocol": 1,
  "slot": 0,
  "team": 1,
  "match_id": "1764211200-123456789-42",
  "state_hz": 60.0,
  "include_frame": true,
  "frame_hz": 10.0,
  "control": {
    "throttle_range": [-1.0, 1.0],
    "steering_range": [-1.0, 1.0],
    "fire": "per_request",
    "timeout_ms": 500
  }
}
```

`team` 是席位所属的 A/B/C/D 队编号，范围为 `0..3`。同一条连接同一时刻只能认领一个席位。发送 `{"type":"release"}` 可以释放当前席位并保持 TCP 连接。

### 自动发现多个席位

服务端不要求训练程序预先知道哪个角色是 RL。先建立一条发现连接，从 `welcome.available_slots` 读取未认领的 RL 席位，再为每个席位建立一条连接并分别发送 `claim`。例如房间中红、黄、蓝为 RL 时，可能得到：

```json
{"available_slots": [1, 2, 3]}
```

固定步进由一条连接独占对局。实时控制客户端可以各自认领一个席位。玩家和内置 AI 席位由游戏控制。

### 固定步进

当 `welcome.fixed_step_ticks` 为正整数时，发送 `{"type":"claim","slot":0,"fixed_step":true}`。服务端发送 `claim_ack` 和初始观测，随后等待动作。每条步进请求的 `actions` 必须包含已认领的席位，并可包含同队的其他 RL 席位。剩余的 RL 坦克由内置 AI 控制。

```json
{
  "type": "step",
  "match_id": "1764211200-123456789-42",
  "seq": 1,
  "actions": {
    "0": {"throttle": 1.0, "steering": 0.0, "fire": true},
    "2": {"throttle": 0.0, "steering": -0.5, "fire": false}
  }
}
```

服务端保持油门和转向，第一物理步尝试一次开火，推进 4 个物理步后返回带有对应 `step_seq` 的 `observation`。提前结算时返回终态。等收到该观测后再发下一条请求。固定步进的 `physics_tick` 从每局的 0 开始，只在实际仿真时递增。等待动作期间，坦克、弹丸和内置 AI 均冻结。

## 控制消息

推荐以 30 至 60 Hz 发送控制：

```json
{
  "type": "control",
  "seq": 128,
  "match_id": "1764211200-123456789-42",
  "throttle": 1.0,
  "steering": -0.25,
  "fire": false
}
```

也可以把三个动作字段放进 `action`：

```json
{
  "type": "control",
  "seq": 129,
  "action": {"throttle": 0.5, "steering": 0.0, "fire": true}
}
```

| 字段 | 含义 |
| --- | --- |
| `throttle` | `1` 前进，`-1` 后退，`0` 停车，服务端限幅到 `[-1, 1]` |
| `steering` | 底盘转向比例，服务端限幅到 `[-1, 1]` |
| `fire` | 每次为 `true` 产生一次开火请求，服务端消费后自动清除 |
| `seq` | 严格递增整数，用于拒绝重复或乱序控制 |
| `match_id` | 可选。出现时必须与当前对局一致 |

服务端每秒最多接受 240 条控制消息。超过 500 ms 未收到新控制时，油门和转向自动归零。暂停、退出确认、本局结束、连接断开或对局切换时也会立即清除控制。

`welcome.applied_controls: true` 表示服务端提供动作确认。每条状态的 `applied_controls` 将已认领席位映射到游戏物理循环已消费的最新控制序号。例如 `{"0": 128, "2": 93}` 表示 0 号和 2 号席位分别已处理到这两个序号。阵亡席位的动作按空操作消费。联合训练可以在一条连接上等待所有席位的序号达到本步发送的值，再用同一帧计算观测和奖励。本局提前结束时，客户端可以直接使用该局终态。

## 状态频率与画面

服务端每帧检查状态发送计划，默认以 60 Hz 发送状态。有窗口的实例默认以最高 10 Hz 附带迷宫区域 PNG，无头实例仅发送结构化状态。

```json
{
  "type": "set_observation",
  "include_frame": false,
  "state_hz": 60,
  "frame_hz": 0
}
```

服务端返回：

```json
{
  "type": "observation_settings_ack",
  "include_frame": false,
  "state_hz": 60.0,
  "frame_hz": 0.0
}
```

`state_hz` 范围为 `1..120`，设为 `0` 时停止推送观测，适用于只提交控制的席位连接。`frame_hz` 范围为 `0..20`。关闭画面时仍可接收结构化状态。TCP 写入积压时，服务端保留正在发送的帧，跳过新的周期性状态，待发送缓冲区腾空后恢复推送。

## 完整状态消息

每条状态都包含当前时刻的完整游戏事实。示例经过省略，实际消息还会包含全部墙段、坦克、弹丸、比分、统计和近期命中事件：

```json
{
  "type": "observation",
  "protocol": 1,
  "seq": 421,
  "match_id": "1764211200-123456789-42",
  "server_time": 91.375,
  "physics_tick": 5482,
  "physics_hz": 60,
  "time_scale": 8.0,
  "phase": "running",
  "self_slot": 0,
  "match": {
    "mode": "local",
    "series_active": true,
    "round": 1,
    "rounds": 3,
    "map_seed": 128374,
    "random_maze": true,
    "map_density": 1,
    "health": 3,
    "team_damage": true,
    "self_damage": true,
    "projectile_count": 4,
    "ammo_per_tank": 10,
    "active_slots": [0, 1],
    "living_alliances": [0, 1],
    "waiting_for_players": false,
    "controls_blocked": false,
    "round_finished": false,
    "series_finished": false,
    "round_countdown_remaining": 0.0,
    "round_result": "",
    "next_round_votes": [0, 0, 0, 0],
    "scores": [
      {"alliance": 0, "name": "A队", "score": 0},
      {"alliance": 1, "name": "B队", "score": 0},
      {"alliance": 2, "name": "C队", "score": 0},
      {"alliance": 3, "name": "D队", "score": 0}
    ],
    "statistics": [
      {
        "slot": 0,
        "values": {
          "movement_distance": 1820.5,
          "shots_fired": 12.0,
          "hits": 3.0,
          "damage_dealt": 3.0,
          "wall_bounces": 5.0,
          "blocked_fire_attempts": 2.0,
          "wall_blocked_distance": 12.5
        }
      }
    ],
    "combat_events": [
      {
        "id": 17,
        "round": 1,
        "physics_tick": 5479,
        "shooter_slot": 0,
        "target_slot": 1,
        "shooter_alliance": 0,
        "target_alliance": 1,
        "damage": 1,
        "target_health_before": 2,
        "lethal": false
      }
    ]
  },
  "world": {
    "coordinate_space": "arena_pixels_y_down",
    "angle_unit": "radians",
    "origin": [30, 24],
    "width": 900,
    "height": 600,
    "wall_width": 6,
    "walls": [[30, 24, 930, 24]],
    "vehicle": {
      "collision_shape": "rectangle",
      "collision_size": [30, 24],
      "max_speed": 155.0,
      "max_turn_speed": 3.0,
      "fire_cooldown": 0.35,
      "muzzle_offset": [26, 0]
    },
    "projectile": {
      "collision_radius": 3.0,
      "speed": 420.0,
      "lifetime": 3.0,
      "max_bounces": 2,
      "damage": 1
    }
  },
  "spawn_points": [
    {"slot": 0, "position": [124.0, 88.0], "rotation": 0.0}
  ],
  "tanks": [
    {
      "slot": 0,
      "active": true,
      "team": "绿方",
      "alliance": 0,
      "alliance_name": "A队",
      "nickname": "训练程序",
      "control_mode": 7,
      "control_name": "强化学习",
      "automated": true,
      "position": [312.5, 248.0],
      "rotation": 0.75,
      "velocity": [42.0, 0.0],
      "health": 3,
      "max_health": 3,
      "alive": true,
      "visible": true,
      "physics_enabled": true,
      "collision_enabled": true,
      "fire_cooldown": 0.12,
      "ammo_remaining": 6,
      "can_fire": false,
      "drive_command": {"throttle": 1.0, "steering": -0.25},
      "motion": {
        "collision_shape": "rectangle",
        "collision_size": [30, 24],
        "max_speed": 155.0,
        "max_turn_speed": 3.0,
        "fire_cooldown": 0.35,
        "muzzle_offset": [26, 0]
      }
    }
  ],
  "projectiles": [
    {
      "instance_id": 98765,
      "position": [412.0, 260.0],
      "rotation": 0.0,
      "velocity": [420.0, 0.0],
      "remaining_life": 2.18,
      "bounces_left": 2,
      "shooter_instance_id": 45678,
      "shooter_collision_exempt": true,
      "shooter_slot": 0,
      "radius": 3.0,
      "damage": 1
    }
  ],
  "include_frame": true,
  "frame": {
    "format": "png_base64",
    "width": 900,
    "height": 600,
    "data": "iVBORw0KGgo...",
    "world_rect": {"x": 30, "y": 24, "width": 900, "height": 600},
    "coordinate_space": "arena_pixels_y_down"
  }
}
```

强化学习对局中，`match.ammo_per_tank` 是每辆参赛坦克每局的初始备弹数，固定为 `10`。`tanks[].ammo_remaining` 是该车的剩余备弹，成功开火消耗 1 发，下一局补满。`match.projectile_count` 报告当前在场弹丸总数。`tanks[].can_fire` 同时考虑对局阶段、席位是否参赛、存活状态、开火冷却和剩余备弹。坦克存活且冷却结束时，因备弹耗尽被拒绝的开火请求会递增该席位的 `match.statistics[].values.blocked_fire_attempts`。该计数每局清零，训练程序按同一训练局内的计数增量计算奖励。所有存活坦克耗尽备弹，且最后一枚弹丸消失后，仍有多支队伍存活则判为平局。

`phase` 为 `running`、`waiting_for_players`、`paused` 或 `round_finished`。`match.active_slots` 列出本局实际参赛席位，`waiting_for_players` 表示联机加载阶段，`controls_blocked` 表示帮助或退出确认框正在冻结输入，`round_countdown_remaining` 是本局结束后自动进入下一局的剩余秒数。`series_finished` 只表示最后一局已经结束，不包含训练语义。`tanks` 固定包含四个席位，未参赛席位通过 `active: false` 表示。弹丸坐标与速度位于同一 Arena 像素坐标系，速度单位为像素/秒，角度单位为弧度，`+y` 向下。

`match.statistics[].values.wall_blocked_distance` 是每辆坦克本局被墙体阻挡的累计移动距离，单位为像素，下一局清零。

`match.statistics[].values.wall_blocked_seconds` 是本局移动被墙阻挡的累计仿真秒数。每个存在被阻挡位移的物理步都累计该步时长，持续顶墙会连续增加，下一局清零。`wall_contacts` 记录开始受阻的次数。训练端同时记录持续时间、受阻时间比例和被阻挡距离。

| 顶层字段 | 内容 |
| --- | --- |
| `server_time`, `physics_tick`, `physics_hz` | 服务端时间、物理帧号和固定物理频率 |
| `phase`, `self_slot` | 当前阶段和本连接的席位编号 |
| `applied_controls` | 每个已认领席位在游戏物理循环中消费的最新控制序号 |
| `match` | 对局规则、地图种子、训练当前局数与目标局数、参赛与存活队伍、比分、本局结果、下一局投票、倒计时、累计统计和近期命中事件 |
| `world` | 坐标约定、地图原点与尺寸、全部墙段、坦克与弹丸物理参数 |
| `spawn_points` | 本局各参赛席位的出生位置和朝向 |
| `tanks` | 固定四个席位的完整状态，包括归属、血量、位姿、速度、碰撞、开火冷却和控制命令 |
| `projectiles` | 场上全部弹丸的位置、速度、寿命、剩余反弹次数、发射者和碰撞豁免状态 |
| `frame` | 可选的迷宫区域 PNG、图像尺寸和对应世界坐标矩形 |

`match.combat_events` 保留当前竞技场最近的 128 条命中事件。事件只在伤害实际生效前记录，`id` 在同一竞技场内递增，`round` 用于区分局次，`physics_tick` 用于对齐前后状态。`shooter_slot` 和 `target_slot` 是竞技场席位，`shooter_alliance` 和 `target_alliance` 是 A/B/C/D 队编号。`target_health_before` 是受击前血量，`lethal` 表示该次伤害足以击毁目标。训练程序可以用新增事件相对上一状态的差集计算敌方伤害、队友伤害、反弹自伤和击杀奖励，而不再从累计统计猜测伤害归属。

状态只描述游戏当前事实。协议没有 `reward`、`done`、`truncated` 或其他训练语义字段。训练项目可以在收到 `phase == "round_finished"` 后发送 `next_round`，让游戏进入下一局。

`welcome.training_round` 与 `match.training_round` 是本次 RL 会话中已开始的训练局序号，从 1 开始递增。`welcome.target_rounds` 与 `match.target_rounds` 是训练程序上传的目标局数，0 表示尚未设置。这些字段仅作为协议元数据，游戏 HUD 不显示训练局数或比分栏，PPO 训练进度由 Python 训练程序输出。

兼容客户端可以在认领席位后发送目标局数。该值不影响训练进度或停止条件，PPO 训练步数与进度由训练程序管理。

```json
{"type":"set_training_target","match_id":"1764211200-123456789-42","target_rounds":10000}
```

成功返回当前进度：

```json
{"type":"training_target_ack","match_id":"1764211200-123456789-42","current_round":1,"target_rounds":10000}
```

`target_rounds` 必须是 0 到 2147483647 之间的整数。消息只能由已认领席位发送。

## 训练局推进

本局结束后发送：

```json
{"type":"next_round","match_id":"1764211200-123456789-42"}
```

成功返回：

```json
{"type":"next_round_ack","slot":0,"match_id":"1764211200-123456789-42"}
```

该请求只允许本地游戏中的强化学习席位使用。服务端会重建竞技场，旧席位绑定失效；训练程序应等待新的 `welcome` 或 `available_slots_changed`，重新认领席位并继续读取 `observation`。若当前阶段不是 `round_finished`，返回 `round_not_finished`。

`welcome.restart_round: true` 表示支持在训练超时后主动重开。发送 `{"type":"restart_round","match_id":"1764211200-123456789-42"}`，成功时收到 `restart_round_ack`。服务端重建竞技场并生成新的 `match_id`。客户端应等待新的标识后再认领席位。

`next_round` 和 `restart_round` 可带可选整数 `seed`，范围为 `0..2147483647`。服务端用它设置下一局的 `match.map_seed`，确定地图、出生点和训练内置 AI 的随机序列。省略时继续生成随机地图种子。该字段仅用于本地强化学习对局。

## 对局切换

竞技场销毁、返回菜单或切换地图时，服务端向已认领连接发送：

```json
{
  "type": "match_end",
  "reason": "match_ended",
  "match_id": "1764211200-123456789-42",
  "slot": 0
}
```

席位绑定会被清除，但 TCP 连接保留。训练程序可以等待新的 `available_slots_changed`，再使用新 `match_id` 重新认领。

## 错误消息

```json
{"type":"error","code":"claim_required","message":"请先认领强化学习席位。"}
```

| 错误码 | 含义 |
| --- | --- |
| `unknown_message` | 消息类型未知 |
| `invalid_json` | JSON 无效，连接将关闭 |
| `message_too_large` | 客户端消息超过 64 KiB，连接将关闭 |
| `invalid_slot` | 席位字段不是整数 |
| `match_not_ready` | 当前没有竞技场或可用席位 |
| `slot_unavailable` | 席位不存在、不是强化学习或已被认领 |
| `claim_required` | 尚未认领席位 |
| `sequence_rejected` | `seq` 未严格递增 |
| `control_rate_limited` | 控制超过 240 条/秒 |
| `invalid_control` | 动作字段无效或不是有限数值 |
| `match_mismatch` | 控制消息属于旧对局 |
| `invalid_observation` | 状态或画面设置无效 |
| `round_not_finished` | 本局尚未结束，不能请求下一局 |
| `round_not_resettable` | 退出确认、帮助界面或换局期间暂时无法重开 |

## 参考客户端

完整的训练、评估和自动启动 Godot 的项目位于 `rl/`。`tools/rl_training/example_client.py` 仍提供零第三方依赖的原始 TCP 示例：

```powershell
python tools/rl_training/example_client.py --slot 0 --no-frame
```

示例会认领席位、持续接收完整状态，并以 30 Hz 提交简单控制。把示例中的策略替换为训练程序即可接入自己的强化学习循环。
