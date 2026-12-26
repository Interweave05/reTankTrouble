# 坦克动动荡强化学习训练项目

这个目录是游戏的本地强化学习训练项目。游戏端提供完整事实状态，奖励、
观测压缩、联合动作和 PPO 训练都在这里完成。

## 席位由房间决定

训练程序不再绑定固定的 `slot`。角色布局在主菜单右下角的独立「强化学习」界面中设置：

- 可以把任意 1～4 个角色设为「强化学习」。
- 其余角色可以设置为玩家或内置 AI。
- 开始对局后，训练程序连接 `127.0.0.1:27045`，读取 RL 席位和队伍。
  PPO 默认控制 RL 席位最多的队伍，数量相同时按 A、B、C、D 的顺序选。
  其余队伍的 RL 车由内置 AI 接手。
- 「并行对局数」可选 1、2、4、8 或 16。训练程序保留当前窗口作为可视化对局，
  并按此数量启动独立的采样环境。额外环境运行在后台 Godot 进程中，不显示窗口。
- 后台副本会沿用可视化对局的 RL 席位、队伍、血量、地图类型与密度和训练速度。原先由玩家
  或外部程序控制的席位，在后台副本中由内置 AI 接替。
- 玩家和内置 AI 席位不会被训练程序控制，游戏继续执行它们自己的输入或 AI。
- 强化学习与普通本地游戏、远程联机完全分离。主菜单右下角的独立入口
  才会启动 RL TCP 服务。
- RL 界面提供 1× 到 64× 的训练速度上限。每个 PPO 动作推进 4 个物理步，等待动作期间仿真冻结。

把红、黄、蓝都设为 A 队 RL，绿设为 B 队 AI，训练程序就会联合控制红、黄、蓝。

## 多席位训练方式

同队受控席位共享一套 PPO 策略。动作空间长度取决于所选队伍的受控席位数，
每个席位 3 维。单车训练只有 3 个动作维度：

```text
MultiDiscrete([3, 5, 2] * RL 席位数)
```

例如两个席位是 `[0, 2]` 时，前 3 维控制 0 号车，后 3 维控制 2 号车。
训练入口会在连接房间后把实际席位固化到 `action_slots`，不会为玩家、内置 AI
或空位采样动作。观测仍按四个角色排列，并额外包含“当前参赛席位”和“当前受
RL 控制席位”的掩码。模型与训练时的 RL 席位数量绑定，改变席位数量后应从头
训练或使用对应布局的模型继续训练。

如果外部程序直接构造 `TankRLMultiEnv`，应在创建环境前把房间中实际开放的
同队席位写入 `action_slots`，例如 `{"action_slots": [0, 2]}`。使用项目自带的
`tank_rl.train` 或 `tank_rl.evaluate` 入口时，这一步会自动完成。

默认 `reward_mode: sum`，把当前受控队伍的席位奖励相加。也可以改为
`mean`，或只使用某个席位的奖励：

```yaml
reward_mode: slot:2
```

## 安装

建议使用 Python 3.10 及以上：

```powershell
cd rl
python -m venv .venv
.venv\Scripts\Activate.ps1
python -m pip install -U pip
python -m pip install -e .
```

PyTorch 会作为 Stable-Baselines3 的依赖安装。若需要特定 CUDA 版本，请先按
PyTorch 官方方式安装，再执行上面的项目安装命令。

## 推荐流程：自己创建房间

默认配置不会自动启动游戏，适合先在界面中自行调整参赛角色。

1. 启动游戏，点击主菜单右下角的「强化学习」。
2. 把任意 1～4 个角色设为「强化学习」。
3. 将其余角色设为玩家、AI 或空位，选择队伍和训练速度后启动训练对局。
4. 在另一个终端运行：

```powershell
cd rl
python -m tank_rl.train --config configs/train_ppo.yaml
```

程序会打印选中的训练队伍和席位。

```text
PPO 训练队伍：A 队，受控席位：(1, 2, 3)
```

如果训练程序先启动，它会等待游戏开启本地 RL 对局，最多等待
`connect_timeout` 秒。

训练入口也可以用 `--parallel-envs` 覆盖游戏界面的并行局数：

```powershell
python -m tank_rl.train --config configs/train_ppo.yaml --parallel-envs 8
```

用 `--training-team B` 可指定训练 B 队。评估命令也支持该参数。

训练进度中的 `total_timesteps` 是所有环境合计的步数，不是每局分别采集的步数。
例如 8 局并行时，每一轮向量环境步进会同时采集 8 个样本。
续训时，`--total-timesteps` 表示从检查点额外采集的步数，进度显示的目标值会包含检查点已有步数。

## 从已有 PPO 检查点续训

在游戏中启动本地强化学习对局。使用 330 万步模型时，沿用之前的队伍和单车 RL 席位。
在仓库根目录的 PowerShell 里运行以下命令：

```powershell
cd rl
.\.venv\Scripts\python.exe -m tank_rl.train --config configs/train_ppo.yaml --resume "models\ppo_tank_multi_3300000_steps.zip" --total-timesteps 1000000
```

评估时使用 `python -m tank_rl.evaluate --model <检查点路径>`。

## 自动启动并行对局

需要由训练脚本自动启动多局时，可以修改 `configs/train_ppo.yaml`：

```yaml
env:
  launch_game: true
  show_game: true
  auto_launch:
    rl_slots: [0, 1, 2]
    ai_slots: [3]
    alliances: [0, 0, 0, 1]
    time_scale: 2.0
```

`auto_launch` 中的布局只用于自动创建游戏进程，不是训练时必须固定席位。游戏
启动完成后，训练环境仍会从服务端读取实际 RL 席位。
自动启动时第一局默认显示窗口，其他并行局在后台运行。将 `show_game` 设为
`false` 可以让所有自动启动的对局都以无界面方式运行。

也可以手动查看启动命令：

```powershell
cd rl
python -m tank_rl.launcher --config configs/train_ppo.yaml --no-headless
```

然后再运行训练，此时配置中的 `launch_game` 保持 `false`。

## 输出

- `models/ppo_tank_multi.zip`：最终 PPO 模型
- `models/<运行目录>/ppo_tank_multi_*_steps.zip`：检查点。每次启动都会打印独立保存目录，续训时将该目录下的文件路径传给 --resume，旧版根目录下的检查点也可继续使用。
- `logs/tensorboard/`：TensorBoard 日志
- `logs/godot/`：自动启动时的 Godot 日志

```powershell
tensorboard --logdir logs/tensorboard
```

训练终端和 TensorBoard 的 `behavior/` 汇总所有并行环境最近 100 个已结束的训练回合，每次 PPO 采样结束时刷新。比例按窗口内合计的分子和分母计算，比例值为 0 到 1。

| 指标 | 统计口径 |
| --- | --- |
| `win_rate_vs_ai` | 对手全由内置 AI 驾驶的正常结局中，训练队获胜的比例。平局计入分母，步数上限截断的回合跳过。 |
| `hit_rate`、`enemy_damage_per_episode`、`enemy_kills_per_episode` | 命中敌方的弹丸数除以实射数，以及受控坦克每回合合计造成的有效敌方伤害和击杀。 |
| `wall_contacts_per_100_steps` | 每 100 个存活坦克决策步中，移动开始被墙阻挡的次数。持续顶墙算一次。 |
| `wall_blocked_seconds_per_episode` | 每回合受控坦克被墙阻挡移动的累计仿真秒数，多车时累加。按游戏物理步计时，持续顶墙期间每步累计。 |
| `wall_blocked_time_ratio` | 被墙阻挡移动的累计时间除以受控坦克存活的累计时间，比例为 0 到 1。 |
| `wall_blocked_distance_per_episode` | 每回合被墙体阻挡的累计移动距离，单位为像素。 |
| `first_enemy_seen_seconds` | 从开局到每辆受控坦克首次与存活敌车之间出现无遮挡视线的平均仿真秒数。开局可见记 0，始终未发现的样本跳过；有效样本数为 `enemy_discoveries`。 |
| `bullet_evasion_rate` | 用预测弹道估计敌方弹丸威胁。移动出预测弹道且未被同一发命中计为躲避，实测命中计为失败。弹丸被提前清除而无法判定的样本跳过，分母见 `evasion_samples`。 |
| `invalid_fire_per_episode`、`blocked_fire_per_episode` | 无效开火包括未发射的开火指令和已结束但未命中敌方的弹丸。分开记录未发射指令，回合结束时仍在途的弹丸跳过。 |
| `reverse_action_ratio`、`rapid_reversals_per_episode` | 存活坦克决策步中倒退指令的占比，以及每回合快速前后换向次数。快速换向沿用 `reward.rapid_reversal_window` 的时长定义，默认 0.25 仿真秒。 |

撞墙和躲弹统计需要更新后的 Godot 项目。使用已有模型续训也会记录这些指标。持续受阻指标需要游戏提供 `wall_blocked_seconds`，连接旧游戏时会跳过这些指标。

## 主要配置

| 参数 | 含义 |
| --- | --- |
| `slots` | 默认 `auto`，从本局 RL 席位中选一队；也可填同队席位列表 |
| `training_team` | 指定 A、B、C 或 D，默认按 RL 席位数量选择 |
| `max_agents` | 单个训练进程最多接管的席位数 |
| `launch_game` | 是否由训练程序自动启动 Godot |
| `training.parallel_envs` | 并行对局数默认值，游戏界面设置优先，范围 1～16 |
| `show_game` | 自动启动时是否显示第一局的窗口，额外并行局始终在后台运行 |
| `target_rounds` | 协议兼容字段，默认 `0`。不会显示在游戏 HUD，也不控制 PPO 训练停止 |
| `auto_launch.rl_slots`、`auto_launch.ai_slots` | 仅在自动启动游戏时使用的角色布局 |
| `auto_launch.alliances` | 自动启动时四个角色所属队伍 |
| `auto_launch.time_scale` | 自动启动训练速度上限，范围 1～64 |
| `reward_mode` | `sum`、`mean` 或 `slot:<索引>` |
| `action_slots` | 训练入口自动填入的受控席位列表，决定动作向量长度 |
| `observation.grid_size` | 墙体栅格尺寸，默认 48×48 |
| `max_episode_steps` | 单个训练 episode 的最大交互步数，触发截断后重建训练对局 |
| `reward.*` | 外部奖励权重，游戏端不读取这些字段 |

## 奖励与观测

默认奖励同时塑造三类行为：

- 主动搜索：在按实际墙体厚度构建的 48×48 图上用 Dijkstra 计算路径距离，横向、纵向和斜向边均使用像素长度。真实位置通过可通行线段连接距离场，计入同一格内的位移。无可通行路径时暂停接近奖励。接近奖励只计算己方移动带来的路径缩短，敌方主动靠近不会产生奖励。每个敌人在每局中只在第一次建立视线时给予一次探索奖励。旧配置中的 `navigation_clearance` 已停用。
- 主动交战：只有命中敌方才获得伤害和击杀奖励。命中队友、反弹自伤、自己受伤和阵亡分别使用独立惩罚。
- 主动躲避：预测每枚弹丸在剩余寿命内对己方坦克的最近距离和到达时间，并按照地图墙段模拟剩余反弹。主动降低威胁会得到奖励，处于威胁轨迹中会有轻惩罚。脱离奖励会重新预测旧弹丸对车辆新位置的威胁，仅在实际危险度下降时发放。

当前默认权重如下。奖励按每点伤害、每单位归一化路径进展或每局事件计算：

| 奖励项 | 默认权重 | 触发条件 |
| --- | ---: | --- |
| `enemy_damage` | `+0.45` | 对敌方造成每点伤害 |
| `enemy_kill` | `+3.0` | 击毁敌方 |
| `ally_damage` | `-0.25` | 对队友造成每点伤害 |
| `self_damage` | `-0.35` | 反弹后命中自身 |
| `damage_taken` | `-0.30` | 自身承受每点伤害 |
| `death` | `-3.0` | 自身被击毁 |
| `enemy_approach` | `+0.85` | 到最近敌人的可通行路径距离缩短 |
| `enemy_visibility` | `+0.12` | 首次因自身移动建立对敌方的视线 |
| `search_exploration` | `+0.025` | 寻敌阶段无碰墙地首次进入一个 32 像素网格，每局每格只计一次 |
| `search_stall` | `-0.06/秒` | 首次采样保留 0.75 仿真秒宽限，此后检查最近 2 秒的净位移，不足 24 像素时按当前步时长扣分。窗口不足 2 秒时使用已有历史，往返移动保留连续历史。战斗、弹丸威胁或空弹时按 `stall_combat_scale=0.25` 计分。当前步造成敌方伤害或主动降低弹丸威胁时免扣 |
| `bullet_avoidance` | `+0.90` | 移动后降低其他坦克发射的弹丸威胁 |
| `bullet_danger` | `-0.06` | 每步按最高弹丸危险度轻惩罚 |
| `bullet_evaded` | `+0.35` | 脱离其他坦克发射的近距离威胁，每枚弹丸对同一席位只计一次，每步最多计两枚 |
| `round_win` / `round_loss` / `round_draw` | `+5.0` / `-2.0` / `-0.25` | 本局结果 |
| `fire` / `blocked_fire` | `-0.04` / `-0.02` | 每发成功发射的备弹成本，以及每次空弹开火请求的惩罚 |
| `wall_bounce` | `0.0` | 墙面反弹仅作为统计，不提供奖励 |
| `rapid_reversal` | `-0.025` | 短时间内在前进和后退之间切换，短暂停车仍计入 |
| `wall_contact` | `-0.035` | 按墙体阻挡的移动距离计分，单步最多扣 0.035 |
| `wall_avoidance` | `0.02` | 寻敌时按行驶方向的净空变化计分。边走边转并增加净空可得分，只有净空缩小到约一个决策步的行驶距离内才扣分。前进和后退适用同一规则 |
| `wall_lookahead` | `64.0` | 沿前进或后退方向检查墙体的距离，单位为像素 |

强化学习对局中每辆参赛坦克每局有 10 发备弹。观测向量包含 48×48 墙体栅格、己方状态、四个角色的状态、按预测威胁排序的至多 10 枚弹丸以及比赛摘要。角色特征包含剩余备弹、当前能否开火、敌方标记、归一化距离和视线可达标记。弹丸特征包含预测最近距离、到达时间、是否继续接近和归一化危险度。场上超过 10 枚弹丸时，TCP 原始状态仍会提供全部弹丸。备弹特征改变了观测维度，旧规则的 PPO 模型需要重新训练。

弹丸预测覆盖当前直线航段和后续反弹，不模拟其他坦克对弹丸的遮挡。训练后的策略会从奖励中学习绕墙搜索和躲弹，代码没有额外硬编码一套“追敌”或“闪避”规则。

绕墙接近敌人和首次发现敌人的奖励仅在坦克存活且有备弹时计入。耗尽备弹后，仍按实际躲弹、在途弹丸的命中和本局结果计分。备弹耗尽后被拒绝的开火请求会记录在席位统计 `blocked_fire_attempts` 中，奖励函数按同一训练局内的计数增量施加 `blocked_fire` 惩罚。开火冷却期间被拒绝的请求不计入该统计。

`wall_bounce` 不允许配置为正数。反弹本身不代表命中或战术收益，保留正奖励会诱导策略反复朝墙开火。

## 控制含义

每个 RL 席位的 3 维动作：

1. 油门：后退、停止、前进
2. 转向：`-1.0`、`-0.5`、`0.0`、`0.5`、`1.0`
3. 开火：不发射、发射一次

训练端通过一条 TCP 连接提交同队联合动作。每步保持油门和转向共 4 个物理步，开火只在第一步尝试一次。游戏返回步进结束时的状态，遇到本局结算时可提前结束该步。更新训练端后，请使用同步更新的 Godot 游戏。

## 评估

先按训练时相同方式创建房间并开始对局，然后运行：

```powershell
cd rl
python -m tank_rl.evaluate --config configs/evaluate.yaml --episodes 10
```

评估程序使用同一套队伍选择规则，并把每局回报、比分和统计写入 `logs/evaluation.json`。默认分别评估确定性动作和随机采样动作各 10 局，两组使用相同的场景种子序列。可用 `--mode deterministic` 或 `--mode stochastic` 单独评估，用 `--seed 10000` 指定序列起点。比较模型时保持布局、血量、地图密度、奖励配置、种子和局数一致。更新后需重新启动 Godot 游戏以启用种子协议。

## 常见问题

**没有发现强化学习席位**

确认已从主菜单独立「强化学习」入口启动对局，至少有一个角色选择「强化学习」
对局。训练程序只监听本机回环地址。

**训练出现 `round_not_finished`**

只在服务端状态进入 `phase == "round_finished"` 后请求下一局。多席位环境会
由一个连接发起下一局，然后重新发现并认领新一局的席位。

**想接自己的算法**

可以使用 `tank_rl.client.RLClient` 自己认领一个或多个席位，也可以复用
`tank_rl.multi_env.TankRLMultiEnv`。完整协议见
[`../docs/rl_training_protocol.md`](../docs/rl_training_protocol.md)。

## 续训参数与诊断日志

`--resume` 会加载检查点权重，并覆盖 YAML 中明确填写的 PPO 参数。未填写的参数沿用检查点值。启动时输出实际参数。本次默认将 `n_epochs` 设为 5、`target_kl` 设为 0.02，减少每批样本的重复更新并启用 KL 提前停止。模型的观测编码和动作编码继续兼容现有检查点。

行为日志新增以下指标，按最近 100 个完整 episode 汇总。

- `stationary_seconds_per_episode` 和 `stationary_time_ratio` 使用实际位移计算，速度低于 5 像素/秒记为静止。
- `moving_turning_time_ratio` 统计实际速度至少 5 像素/秒且实际角速度至少 0.1 弧度/秒的时间比例。
- `active_discovery_rate` 的分母是开局看不到任何敌人的受控车辆数，分子是其中后来因自身移动建立新视线的车辆数。固定当前敌人位置，旧位置仍不可见才计入。该指标衡量可观测的移动归因，不能证明策略的主观意图。
- `active_enemy_seen_seconds` 仅统计主动发现成功的车辆，配合 `active_search_samples`、`active_enemy_discoveries` 阅读。
- `reward_sum/*` 是各奖励项的每局平均累计值，聚合方式与 `reward_mode` 一致。
- `reward_triggers/*` 是各聚合奖励项非零的决策步数的每局平均值。
- `ai_timeouts` 记录对内置 AI 的超时局。超时计入胜率分母。

导航使用圆形净空近似矩形车身的安全空间。贴墙位置无法连接安全距离场时不发接近奖励，仍可获得探索、实际交战和躲弹奖励。前进与后退采用相同的停滞和移动标准。
