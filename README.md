<div align="center">

# 坦克动动荡 · reTankTrouble

**隔着一堵墙，照样能打中对手。也可能打中自己。**

一款用 Godot 制作的俯视角坦克对战游戏。最多四辆车，同屏、远程联机，或让你写的 AI 上场。

[![最新版本](https://img.shields.io/github/v/release/Interweave05/reTankTrouble?label=Release&color=39723e)](https://github.com/Interweave05/reTankTrouble/releases/latest)
![Godot 4.7.2](https://img.shields.io/badge/Godot-4.7.2-41433e)
![Windows 和 Linux](https://img.shields.io/badge/Windows%20%7C%20Linux-x64%20%2F%20x86-a33a2d)

[下载游戏](#下载游戏) · [开一局](#开一局) · [操作](#操作) · [远程联机](#远程联机) · [接入自己的-ai](#接入自己的-ai) · [从源码运行](#从源码运行)

<img src="docs/match.png" width="680" alt="四车混战实机截图，绿车和黄车在中央走廊交火，红车和蓝车从两侧包抄">

<sub>想试试这张图？选择「左右对称迷宫」，密度选「标准」，首局种子填 789。</sub>

</div>

## 下载游戏

| 系统 | 64 位（常用） | 32 位 | 解压后启动 |
| --- | --- | --- | --- |
| Windows | [x64 · ZIP][win64] | [x86 · ZIP][win32] | 双击 `reTankTrouble.exe` |
| Linux | [x64 · tar.gz][linux64] | [x86 · tar.gz][linux32] | 在游戏目录运行 `./reTankTrouble` |

压缩包内的资源已内置到可执行文件，不需要额外的 `.pck` 文件。上表对应 **v0.1.1**，SHA-256 校验文件和历史版本见 [Releases](https://github.com/Interweave05/reTankTrouble/releases)。

## 开一局

第一次玩，点 **本地游戏**，保留默认设置，进入角色选择后点 **开始对战**。你用 WASD 控制绿车，对手是红色的普通 AI。每辆车有 3 点血，每发打掉 1 点，默认打 3 局。

> **先试一发反弹球。** 贴墙开火前，先想想炮弹会从哪里回来。默认能反弹两次，反弹后会伤到自己。队友伤害可以单独开启。

| 想怎么玩 | 试试这样设置 |
| --- | --- |
| 两个人共用一台电脑 | 把红车改为玩家，选「方向键 + 回车」，绿车保留「WASD + 空格」 |
| 和朋友挑战噩梦 AI | 两名玩家选 A 队，另外两辆车选 B 队，分别设置 AI 难度 |
| 四车混战 | 每辆车各选一队，地图选「每局随机迷宫」 |
| 看 AI 自己打 | 四个席位都交给 AI，用同一张图比较不同难度的走位 |

**车身颜色用来认车，A、B、C、D 决定阵营。** 同队可以有多辆车，至少两队参赛即可开局。

<details>
<summary><b>自定义规则、地图与计分</b></summary>

本地玩家和远程房主都可以在「对局设置」里修改规则。远程房主保存后，其他玩家可以查看设置和首局预览。

| 规则 | 范围 | 默认值 |
| --- | --- | --- |
| 每车血量 | 1～10 | 3 |
| 对战局数 | 1～15 | 3 |
| 单局时间 | 0～600 秒 | 180 秒 |
| 出生保护 | 0～3 秒，保护期间可移动、禁止开火 | 关闭 |
| 每车每局备弹 | 0～999 发 | 不限 |
| 每车同时在场弹数 | 0～10 发 | 不限 |
| 反弹次数 | 0～5 次 | 2 次 |
| 弹丸寿命 | 1～10 秒 | 3 秒 |
| 开火间隔 | 0.1～2 秒 | 0.35 秒 |

单局时间、备弹和在场弹数填 0 表示不限。成功开火才扣除备弹，弹丸消失只释放在场名额。所有存活坦克耗尽备弹后，若最后一发弹丸消失时仍有多队存活，本局判平。强化学习沿用独立配置，每车每局 10 发。

**地图** · 经典地图固定布局，双人对角出生。随机和左右对称迷宫都有稀疏、标准、密集三档；「纯空地」只保留四周边界墙。点击「换一张」或输入种子即可预览，后续每局种子加 1。对称迷宫中，双车和四车的出生位置与朝向成对镜像，三车分散选点。

**胜负** · 最后存活的队伍得 1 分。所有队伍同时被消灭，或超时后仍有多队存活，都算平局。打完设定局数后按总分判胜。结算表列出里程、发射数、命中数、命中率、伤害和反弹次数，命中与伤害只统计敌方。

</details>

## 操作

| 方案 | 前进 / 后退 | 转向 | 开火 |
| --- | --- | --- | --- |
| WASD | <kbd>W</kbd> / <kbd>S</kbd> | <kbd>A</kbd> / <kbd>D</kbd> | <kbd>空格</kbd> |
| 方向键 | <kbd>↑</kbd> / <kbd>↓</kbd> | <kbd>←</kbd> / <kbd>→</kbd> | <kbd>回车</kbd> |
| IJKL | <kbd>I</kbd> / <kbd>K</kbd> | <kbd>J</kbd> / <kbd>L</kbd> | <kbd>O</kbd> |
| 鼠标 | 按住左键前进，同时按住 <kbd>Shift</kbd> 倒退 | 按住左键跟随指针 | 右键 |

- <kbd>F1</kbd> 或右上角 **？** 打开操作指南。<kbd>Esc</kbd> 关闭指南或打开退出确认。联机时对局继续进行。
- <kbd>R</kbd> 进入下一局或确认重赛。本地局间倒计时为 3 秒，联机需所有在线玩家确认。
- <kbd>F3</kbd> 查看性能数据。本地玩家和房主看到 AI 耗时与帧率，加入者看到延迟、抖动和缺帧等网络数据。

## 远程联机

1. **房主**进入「远程联机 → 创建房间」，保留给朋友的席位设为「玩家」，其余位置可加入 AI。
2. **朋友**进入「远程联机 → 加入房间」，从局域网列表选房，或输入房主的 IPv4、IPv6 或域名。自定义端口写成 `IPv4:端口` 或 `[IPv6]:端口`。
3. **各自选车、选队**，由房主开始对战。无人认领的玩家席位会留空，开局后掉线的车辆由 AI 接管。

<details>
<summary><b>搜不到房间或连接超时？</b></summary>

- **先试直连。** 在同一局域网内输入房主的内网 IPv4。能直连但列表为空时，检查「设置 → 局域网网卡」，选择实际连接的 Wi-Fi 或以太网网卡。
- **检查端口。** 搜房使用 UDP `27043`，对局使用 UDP `27042`。Windows 防火墙需允许游戏通过当前网络。多张网卡发现的同一房间会合并显示。
- **跨网联机。** 公网 IPv4 通常需要将 UDP `27042` 转发到房主电脑。运营商 CGNAT 可能影响端口转发。IPv6 请使用全局地址，并检查路由器和主机的入站规则。
- **检查版本。** 当前联机协议为 v4，建议所有人下载同一版本。每局加载最多等待 15 秒，超时席位由 AI 接管。

</details>

## 六档内置 AI

| 难度 | 你会遇到什么 |
| --- | --- |
| 简单 | 绕墙追击，看到你就直接瞄准 |
| 普通 | 预判移动，保持距离，主动躲弹 |
| 困难 | 趁你装填时换位，直射受阻时尝试一次反弹 |
| 疯狂 | 抢占侧翼，优先追击残血对手，在闪避中反击 |
| 噩梦 | 探头诱射，利用反弹封住出口，和队友协同包夹 |
| 地狱 | 学习你的闪避习惯，预判反击，连续射击封锁退路 |

<details>
<summary><b>地狱 AI 如何推演对手的反应？</b></summary>

地狱 AI 从噩梦的走位搜索中保留最多 4 条计划。双方能直接交火时，计算时间允许的话，它会把每条计划与对手的 7 种反应配对，比较双方在接下来 0.72 秒内的射击机会，并将弹丸抵达时的走位外推至 1.44 秒。评分同时考虑对手最常用的反应和对自己最不利的反击。

它每 0.1 秒观察一次对手的实际移动，分别统计平时和来弹逼近时的动作变化。同一场比赛内，下一局会沿用各对手的反应记录。新比赛重新学习。

备弹充足时，它会预测在途弹丸经过墙面反弹后能封住哪些路线，优先瞄准剩余出口。对手转身或装填时，它会尝试抢占近射位置。

在仓库根目录用 PowerShell 复测地狱与噩梦的对战。默认在纯空地和随机迷宫各跑 6 组，每组交换席位打两局。输出中的胜场、开火数和命中数均按噩梦、地狱的顺序排列。多车共享搜索时间，复跑结果可能有差异。

```powershell
$env:AI_BENCHMARK_PAIR = "AI_NIGHTMARE:AI_HELL"
$env:AI_BENCHMARK_FIRST_SEED = "7300"
$env:AI_BENCHMARK_AMMO = "0"       # 每车备弹，0 表示无限
$env:AI_BENCHMARK_COOLDOWN = "0.35"
.\Godot_v4.7.2\Godot_v4.7.2-stable_win64_console.exe --headless --path game --fixed-fps 60 --script (Resolve-Path .\tools\benchmark_ai_difficulty.gd).Path
```

</details>

<details>
<summary><b>噩梦 AI 如何选择下一步？</b></summary>

噩梦 AI 记录每个对手最近约 4 秒的移动，估算直行、停车、倒退和转弯的概率。对手连续换向时，AI 会缩短瞄准提前量。

当剩余备弹不多于目标的血量时，AI 会放弃反弹试射，主动拉近距离，瞄准车身中心。开火前，它会根据炮弹飞行时间和对手的朝向、车速上限、转速上限，估算对手还有多少横移空间。对手仍能轻易躲开时，它会继续接近，遇到来弹仍能紧急避让。

它按 0.06 秒分段预测未来 0.72 秒，通过滚动时域进化算法（RHEA）比较 12 步走位序列。发射间隔单独用于评估开火后有多久无法还击。每轮搜索会平移上轮最优序列，和维持当前动作、按路径行驶等候选一起评分，保留前 4 条，最多进行两代交叉和连续片段变异，每代最多生成 6 条候选。

搜索延期时，坦克继续执行已选动作。近距离来弹或车体受阻时，它可以立即改变方向。长时间未能造成伤害时，AI 会尝试换位，各车的换位时长略有差异，减少双方同步进退。

多辆噩梦 AI 错帧规划，共享当帧墙面射线缓存，根据剩余计算时间调整反弹扫描和进化搜索。执行首步后继续规划，切换目标时清空旧计划。弹丸按各段相对运动与旋转车体求交。直射受阻时，AI 会在 360° 范围内搜索一至两次反弹的路线，再按实际炮口方向复核。同队噩梦 AI 在本局内共享目标、走位意向和射击方向。

### 噩梦 AI 自动调参

在仓库根目录用 PowerShell 运行以下命令，将第一行改为本机 Godot 控制台程序的路径。默认只输出结果，在命令末尾追加 `--apply` 可保存通过复核的参数。

```powershell
$godot = ".\Godot_v4.7.2\Godot_v4.7.2-stable_win64_console.exe"
$tuner = (Resolve-Path .\tools\tune_nightmare.gd).Path
& $godot --headless --path game --fixed-fps 60 --script $tuner -- --pairs=6 --trials=10 --seconds=30 --seed=1820
```

调参器从本机当前权重出发，逐步缩小对来弹风险、射击收益、接近目标、瞄准和交战距离的扰动。`pairs` 控制每组地图数，`trials` 控制候选数，`seconds` 限制单局模拟秒数，`seed` 指定起始种子。每张地图跑三局，每车 3 点血。

- **两局对抗**。候选与疯狂 AI 交换出生位，记录胜负和血量差。超时按未决处理。
- **一局镜像**。两辆噩梦使用相同候选权重，每车 10 发备弹，按地图顺序交替使用 0.35 秒和 2 秒冷却。记录平局（含超时）、双方零开火的局数、命中数和每车每秒直接换向次数。

候选需要保持对抗胜场不减、负场不增，镜像平局和双方零开火局数也不能增加。评分优先比较净胜场，再综合血量差和镜像表现。最终候选还须在另一组地图上按同样规则超过原参数。

通过复核并启用保存后，新建的噩梦 AI 会读取 `user://nightmare_v1.json`，调参器会打印实际路径。移走该文件可恢复默认权重。

单独复测 3 发镜像时，使用上面的 `$godot` 路径运行下列命令。测试使用种子 5100～5105、3 血、每车 3 发、0.35 秒冷却，限时 45 秒。若至少一半对局打平、总命中率低于 75%，或出现超时、双方零开火、备弹异常，测试返回非零退出码。

```powershell
& $godot --headless --path game --fixed-fps 60 --script (Resolve-Path .\tools\test_nightmare_ammo.gd).Path
```

</details>

## 接入自己的 AI

想练视觉识别，可以让程序看着游戏画面找敌人。想训练策略，可以直接读取完整状态，在本机并行跑对局。

| | 外部 AI | 强化学习 |
| --- | --- | --- |
| 入口 | 本地或远程房间里选择「外部 AI」 | 主菜单右下角「强化学习」 |
| 连接 | WebSocket · `ws://127.0.0.1:27044` | TCP · `127.0.0.1:27045` |
| 可见信息 | 己方状态、静态地图和画面，敌车位置需自行识别 | 全部坦克、弹丸、地图、规则与战斗事件 |
| 文档 | [外部 AI 协议](docs/external_agent_protocol.md) | [训练协议](docs/rl_training_protocol.md) · [PPO 训练指南](rl/README.md) |

<details>
<summary><b>外部 AI 的连接流程</b></summary>

开始对局后，程序依次发送 `hello` 和 `claim` 认领席位，收到 `observation` 后用 `control` 提交油门、转向和开火指令。收到 `match_end` 后，下一局需要重新认领。远程联机由房主托管外部 AI。

默认状态频率为 15 Hz，画面为 5 Hz，控制上限为 60 Hz。超过 500 毫秒没有收到有效控制时，坦克自动停车。可通过 `TANK_AGENT_BIND` 和 `TANK_AGENT_PORT` 设置监听地址与端口。

</details>

<details>
<summary><b>启动一次本地 PPO 训练</b></summary>

在训练界面选一辆强化学习坦克和一辆敌队内置 AI，先用单个对局启动。准备好仓库源码和 Python 环境后，在仓库根目录运行以下命令。

```shell
cd rl
python -m pip install -e .
python -m tank_rl.train --config configs/train_ppo.yaml
```

训练程序自动识别席位。PPO 每次控制一支队伍，可用 `--training-team B` 指定。每车每局 10 发备弹，每次联合动作推进 4 个物理步。训练速度上限为 64×，支持 1、2、4、8、16 个并行对局。一个窗口显示实况，其余实例在后台运行。`total_timesteps` 统计所有对局的合计采样步数。

</details>

## 从源码运行

用 **Godot 4.7.2 标准版**导入 [game/project.godot](game/project.godot)，按 <kbd>F5</kbd> 打开主菜单。

| 想修改 | 从这里开始 |
| --- | --- |
| 菜单与房间设置 | [game/menu](game/menu/) |
| 对局规则、地图与 AI | [game/arena](game/arena/) |
| 移动、受击与弹道 | [game/tank](game/tank/) · [game/projectile](game/projectile/) |
| 联机与智能体通信 | [game/network](game/network/) |
| 训练、奖励和评估 | [rl/tank_rl](rl/tank_rl/) |

<details>
<summary><b>地图生成和联机同步细节</b></summary>

普通随机地图检查四个互相隔墙的可通行出生格，最多尝试 8 次后回退到固定种子。选点时比较各车到地图中心和最近敌人的寻路距离，优先保留环路。

- **移动** · 主机每个物理帧确认已处理的输入。加入者先在本机预测最多 250 毫秒，再按快照校正。其他车辆和弹丸根据网络抖动调整插值缓冲。
- **射击** · 主机判定弹丸生成、命中和伤害。开火消息晚于移动输入时，主机可回看约 150 毫秒内的朝向，从车身当前位置发射。
- **弹道** · 协议 v4 以 1/16 像素精度记录弹丸位置，每弹 8 字节，每个反弹点增加 4 字节。客户端沿反弹折线还原轨迹。

</details>

**后续计划** · 对局回放与调试图层、C++ SDK、浏览器观战，以及参考 RMUL 场地设计的固定地图。

[反馈问题](https://github.com/Interweave05/reTankTrouble/issues) · [查看全部版本](https://github.com/Interweave05/reTankTrouble/releases)

[win64]: https://github.com/Interweave05/reTankTrouble/releases/download/v0.1.1/reTankTrouble-v0.1.1-Windows-x64.zip
[win32]: https://github.com/Interweave05/reTankTrouble/releases/download/v0.1.1/reTankTrouble-v0.1.1-Windows-x86.zip
[linux64]: https://github.com/Interweave05/reTankTrouble/releases/download/v0.1.1/reTankTrouble-v0.1.1-Linux-x64.tar.gz
[linux32]: https://github.com/Interweave05/reTankTrouble/releases/download/v0.1.1/reTankTrouble-v0.1.1-Linux-x86.tar.gz
