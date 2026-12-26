"""PPO 训练入口，支持一局可视化和多局并行采样。"""

from __future__ import annotations

import argparse
import copy
import math
import sys
import time
from collections import deque
from contextlib import ExitStack
from functools import partial
from tempfile import mkdtemp
from pathlib import Path
from typing import Any

import yaml
from stable_baselines3.common.callbacks import BaseCallback

from .client import RLClient
from .launcher import GameLauncher
from .metrics import summarize_metrics


RL_ROOT = Path(__file__).resolve().parents[1]
MAX_PARALLEL_ENVS = 16
RL_CONTROL_MODE = 7
EMPTY_CONTROL_MODE = 0
SLOT_COUNT = 4


def main() -> None:
    parser = argparse.ArgumentParser(description="训练坦克动动荡强化学习 AI")
    parser.add_argument("--config", default="configs/train_ppo.yaml")
    parser.add_argument("--resume", default=None, help="从已有 SB3 模型继续训练")
    parser.add_argument(
        "--total-timesteps",
        type=int,
        default=None,
        help="本次追加采样步数；续训时从检查点步数继续累计",
    )
    parser.add_argument("--parallel-envs", type=int, default=None, help="覆盖并行对局数，范围 1～16")
    parser.add_argument("--training-team", type=str.upper, choices=("A", "B", "C", "D"), help="指定 PPO 控制的队伍")
    parser.add_argument("--model", default=None, help="覆盖配置中的模型输出路径")
    parser.add_argument("--seed", type=int, default=None)
    parser.add_argument("--no-launch", action="store_true", help="连接已经运行的游戏（默认行为）")
    parser.add_argument("--launch", action="store_true", help="按配置自动启动 Godot 本地训练对局")
    args = parser.parse_args()

    config_path = _resolve_path(args.config)
    config = _load_yaml(config_path)
    env_config = copy.deepcopy(config.get("env", {}))
    training_config = copy.deepcopy(config.get("training", {}))
    _ppo_parameters(training_config, explicit_only=True)
    if args.launch:
        env_config["launch_game"] = True
    elif args.no_launch:
        env_config["launch_game"] = False
    if args.seed is not None:
        env_config["seed"] = args.seed
    if args.training_team is not None:
        env_config["training_team"] = args.training_team
    _resolve_env_paths(env_config)

    launch_game = bool(env_config.get("launch_game", False))
    running_welcome = {} if launch_game else _read_running_game(env_config)
    parallel_envs = _parallel_env_count(
        args.parallel_envs,
        training_config,
        running_welcome,
    )
    base_port = int(env_config.get("port", 27045))
    if base_port < 1 or base_port + parallel_envs - 1 > 65535:
        raise ValueError("并行对局使用的 TCP 端口超出有效范围。")

    slots = _apply_action_slots(
        env_config,
        _training_slots(running_welcome, env_config),
    )
    seed = args.seed if args.seed is not None else int(env_config.get("seed", 42))
    env_configs = _build_env_configs(
        env_config,
        parallel_envs,
        launch_game=launch_game,
        running_welcome=running_welcome,
    )
    print(f"PPO 训练队伍：{env_config['training_team']} 队，受控席位：{slots}")
    visible_games = int(not launch_game or bool(env_config.get("show_game", True)))
    print(f"并行对局：{parallel_envs} 局（可视化 {visible_games} 局，其余局在后台运行）")
    print("total_timesteps 表示所有并行对局合计的采样步数。")

    from stable_baselines3 import PPO
    from stable_baselines3.common.callbacks import CallbackList, CheckpointCallback
    from stable_baselines3.common.vec_env import DummyVecEnv, SubprocVecEnv

    model_name = "ppo_tank_multi"
    model_path = _resolve_path(args.model or training_config.get("model_path") or f"models/{model_name}.zip")
    model_path.parent.mkdir(parents=True, exist_ok=True)
    log_dir = _resolve_path(training_config.get("tensorboard_log", "logs/tensorboard"))
    log_dir.mkdir(parents=True, exist_ok=True)
    tensorboard_log = str(log_dir) if training_config.get("tensorboard", True) else None

    games = ExitStack()
    env = None
    completed = False
    try:
        # 训练主进程持有全部游戏，worker 只采样，异常退出时仍能统一回收。
        for worker_config in env_configs:
            if worker_config["launch_game"]:
                launcher = GameLauncher(worker_config)
                games.callback(launcher.stop)
                launcher.start()
                worker_config["launch_game"] = False
        env_factories = [partial(_create_monitored_env, worker_config) for worker_config in env_configs]
        if parallel_envs == 1:
            env = DummyVecEnv(env_factories)
        else:
            env = SubprocVecEnv(env_factories, start_method="spawn")

        policy_kwargs = {"net_arch": [256, 256, 128]}
        if args.resume:
            overrides = _ppo_parameters(training_config, explicit_only=True)
            model = PPO.load(
                str(_resolve_path(args.resume)),
                env=env,
                device=training_config.get("device", "auto"),
                **overrides,
            )
            model.tensorboard_log = tensorboard_log
            reset_num_timesteps = False
        else:
            model = PPO(
                training_config.get("policy", "MlpPolicy"),
                env,
                **_ppo_parameters(training_config),
                policy_kwargs=policy_kwargs,
                tensorboard_log=tensorboard_log,
                device=training_config.get("device", "auto"),
                seed=seed,
                verbose=1,
            )
            reset_num_timesteps = True

        print("实际 PPO 参数", {
            key: getattr(model, key) for key in (
                "learning_rate", "n_steps", "batch_size", "n_epochs", "target_kl",
                "gamma", "gae_lambda", "ent_coef",
            )
        })
        env.seed(seed)
        checkpoint_every = int(training_config.get("checkpoint_every", 50000))
        callbacks: list[BaseCallback] = [TrainingProgressCallback(), BehaviorMetricsCallback()]
        if checkpoint_every > 0:
            run_prefix = time.strftime("%Y%m%d-%H%M%S-")
            checkpoint_dir = mkdtemp(prefix=run_prefix, dir=model_path.parent)
            print(f"本次训练检查点目录：{checkpoint_dir}")
            callbacks.append(CheckpointCallback(
                save_freq=max(1, (checkpoint_every + parallel_envs - 1) // parallel_envs),
                save_path=checkpoint_dir,
                name_prefix=model_path.stem,
                save_replay_buffer=False,
                save_vecnormalize=False,
            ))

        total_timesteps = args.total_timesteps or int(training_config.get("total_timesteps", 1_000_000))
        model.learn(
            total_timesteps=total_timesteps,
            callback=CallbackList(callbacks),
            reset_num_timesteps=reset_num_timesteps,
            tb_log_name=model_name,
        )
        model.save(str(model_path.with_suffix("")))
        print(f"模型已保存到 {model_path}")
        completed = True
    finally:
        try:
            games.close()
        except Exception as error:
            print(f"警告：关闭 Godot 对局时发生错误：{error}", file=sys.stderr)
        finally:
            if env is not None:
                try:
                    _close_training_env(env, graceful=completed)
                except Exception as error:
                    print(f"警告：关闭训练环境时发生错误：{error}", file=sys.stderr)


def _close_training_env(env, *, graceful: bool) -> None:
    from stable_baselines3.common.vec_env import SubprocVecEnv

    if not isinstance(env, SubprocVecEnv):
        env.close()
        return
    if graceful and not env.waiting:
        try:
            env.close()
            return
        except (EOFError, OSError):
            pass
    # SB3 在 step_wait 中途失败后会再次等待已取走的结果。
    for process in env.processes:
        if process.is_alive():
            process.terminate()
    for remote in env.remotes:
        remote.close()
    for process in env.processes:
        process.join(timeout=5)


def _create_monitored_env(config: dict[str, Any]):
    from stable_baselines3.common.monitor import Monitor

    from .multi_env import TankRLMultiEnv

    return Monitor(TankRLMultiEnv(config))


class BehaviorMetricsCallback(BaseCallback):
    def __init__(self) -> None:
        super().__init__()
        self.recent_episodes: deque[dict[str, float]] = deque(maxlen=100)

    def _on_step(self) -> bool:
        for info in self.locals["infos"]:
            metrics = info.get("behavior_metrics")
            if metrics is not None:
                self.recent_episodes.append(metrics)
        return True

    def _on_rollout_end(self) -> None:
        for metric, value in summarize_metrics(self.recent_episodes).items():
            namespace = "" if metric.startswith(("reward_sum/", "reward_triggers/")) else "behavior/"
            self.logger.record(f"{namespace}{metric}", value)


def _ppo_parameters(config: dict[str, Any], *, explicit_only: bool = False) -> dict[str, Any]:
    defaults = {
        "learning_rate": 3e-4, "n_steps": 2048, "batch_size": 256,
        "n_epochs": 10, "gamma": .995, "gae_lambda": .95,
        "ent_coef": .01, "clip_range": .2, "target_kl": None,
    }
    values = {}
    for key, default in defaults.items():
        if explicit_only and key not in config:
            continue
        raw = config.get(key, default)
        if key == "target_kl" and raw is None:
            values[key] = None
            continue
        value = float(raw)
        if not math.isfinite(value):
            raise ValueError(f"{key} 必须为有限数值。")
        if key in {"n_steps", "batch_size", "n_epochs"}:
            if value < 1 or not value.is_integer():
                raise ValueError(f"{key} 必须为正整数。")
            value = int(value)
        elif key in {"gamma", "gae_lambda"}:
            if not 0 <= value <= 1:
                raise ValueError(f"{key} 必须在 0..1 范围内。")
        elif value < 0 or (key != "ent_coef" and value == 0):
            raise ValueError(f"{key} 超出有效范围。")
        values[key] = value
    return values


class TrainingProgressCallback(BaseCallback):
    def __init__(self) -> None:
        super().__init__(verbose=0)
        self.started_at = 0.0
        self.last_report_at = 0.0
        self.start_timesteps = 0
        self.target_timesteps = 0

    def _on_training_start(self) -> None:
        self.started_at = time.monotonic()
        self.last_report_at = self.started_at
        self.start_timesteps = int(self.num_timesteps)
        self.target_timesteps = int(self.model._total_timesteps)
        fraction = min(1.0, self.start_timesteps / max(1, self.target_timesteps))
        print(
            f"训练进度：{self.start_timesteps:,} / {self.target_timesteps:,} 步"
            f"（{fraction * 100:.1f}%）",
            flush=True,
        )

    def _on_step(self) -> bool:
        now = time.monotonic()
        if now - self.last_report_at < 1.0:
            return True
        elapsed = max(0.001, now - self.started_at)
        current = int(self.num_timesteps)
        target = max(1, self.target_timesteps)
        fraction = min(1.0, current / target)
        fps = max(0.0, current - self.start_timesteps) / elapsed
        remaining_seconds = max(0.0, target - current) / max(0.001, fps)
        print(
            f"\r训练进度：{current:,} / {target:,} 步（{fraction * 100:.1f}%）"
            f" | {fps:.1f} 步/秒 | 已运行 {_format_duration(elapsed)}"
            f" | 预计剩余 {_format_duration(remaining_seconds)}",
            end="",
            flush=True,
        )
        self.last_report_at = now
        return True

    def _on_training_end(self) -> None:
        elapsed = max(0.0, time.monotonic() - self.started_at)
        current = int(self.num_timesteps)
        target = max(1, self.target_timesteps)
        message = (
            f"训练进度：{current:,} / {target:,} 步"
            f"（{min(100.0, current / target * 100.0):.1f}%）"
            f" | 已运行 {_format_duration(elapsed)}"
        )
        print(f"\r{message}".ljust(100), flush=True)


def _format_duration(seconds: float) -> str:
    total_seconds = max(0, int(seconds))
    hours, remainder = divmod(total_seconds, 3600)
    minutes, seconds_left = divmod(remainder, 60)
    if hours:
        return f"{hours}小时{minutes:02d}分{seconds_left:02d}秒"
    if minutes:
        return f"{minutes}分{seconds_left:02d}秒"
    return f"{seconds_left}秒"


def _read_running_game(env_config: dict[str, Any]) -> dict[str, Any]:
    timeout = float(env_config.get("connect_timeout", 60.0))
    client = RLClient(
        host=str(env_config.get("host", "127.0.0.1")),
        port=int(env_config.get("port", 27045)),
        connect_timeout=timeout,
    )
    try:
        client.connect()
        deadline = time.monotonic() + timeout
        welcome_seen = False
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                raise TimeoutError("等待可视化训练对局开放强化学习席位超时。")
            try:
                message = client.receive(min(0.5, remaining))
            except TimeoutError:
                continue
            if str(message.get("type")) == "welcome":
                if not message.get("fixed_step_ticks") or not message.get("restart_round"):
                    raise RuntimeError("当前 Godot 版本缺少训练协议更新，请重启更新后的游戏。")
                welcome_seen = True
            if welcome_seen and client.available_slots:
                return {
                    "available_slots": list(client.available_slots),
                    "training_config": client.training_config.copy(),
                }
    finally:
        client.close()


def _parallel_env_count(
    cli_value: int | None,
    training_config: dict[str, Any],
    running_welcome: dict[str, Any],
) -> int:
    if cli_value is not None:
        value = cli_value
    else:
        game_config = running_welcome.get("training_config", {})
        value = game_config.get("parallel_games") if isinstance(game_config, dict) else None
        if value is None:
            value = training_config.get("parallel_envs", 1)
    try:
        count = int(value)
    except (TypeError, ValueError) as exc:
        raise ValueError("并行对局数必须是 1～16 的整数。") from exc
    if count < 1 or count > MAX_PARALLEL_ENVS:
        raise ValueError("并行对局数必须在 1～16 之间。")
    return count


def _build_env_configs(
    base_config: dict[str, Any],
    parallel_envs: int,
    *,
    launch_game: bool,
    running_welcome: dict[str, Any],
) -> list[dict[str, Any]]:
    launch_settings = _background_launch_settings(base_config, running_welcome)
    base_port = int(base_config.get("port", 27045))
    configs: list[dict[str, Any]] = []
    for index in range(parallel_envs):
        worker_config = copy.deepcopy(base_config)
        worker_config["port"] = base_port + index
        worker_config["parallel_games"] = parallel_envs
        worker_config["launch_game"] = launch_game if index == 0 else True
        if worker_config["launch_game"]:
            worker_config["auto_launch"] = copy.deepcopy(launch_settings)
            for key in ("health", "random_maze", "map_density", "team_damage"):
                worker_config[key] = launch_settings[key]
            worker_config["headless"] = index > 0 or not bool(base_config.get("show_game", True))
        configs.append(worker_config)
    return configs


def _background_launch_settings(
    base_config: dict[str, Any],
    running_welcome: dict[str, Any],
) -> dict[str, Any]:
    game_config = running_welcome.get("training_config", {})
    available_slots = running_welcome.get("available_slots", [])
    controls = game_config.get("controls") if isinstance(game_config, dict) else None
    alliances = game_config.get("alliances") if isinstance(game_config, dict) else None
    if isinstance(controls, list) and len(controls) == SLOT_COUNT:
        try:
            control_modes = [int(mode) for mode in controls]
        except (TypeError, ValueError):
            control_modes = []
        if len(control_modes) == SLOT_COUNT:
            rl_slots = [slot for slot, mode in enumerate(control_modes) if mode == RL_CONTROL_MODE]
            if not rl_slots:
                rl_slots = _valid_slots(available_slots)
            ai_slots = [
                slot for slot, mode in enumerate(control_modes)
                if mode != EMPTY_CONTROL_MODE and slot not in rl_slots
            ]
            return {
                "rl_slots": rl_slots,
                "ai_slots": ai_slots,
                "alliances": _four_ints(alliances, [0, 1, 2, 3]),
                "health": int(game_config.get("health", base_config.get("health", 3))),
                "random_maze": bool(game_config.get("random_maze", base_config.get("random_maze", True))),
                "map_density": int(game_config.get("map_density", base_config.get("map_density", 1))),
                "team_damage": bool(game_config.get("team_damage", base_config.get("team_damage", True))),
                "time_scale": float(game_config.get("time_scale", 1.0)),
            }

    auto_launch = base_config.get("auto_launch", {})
    if not isinstance(auto_launch, dict):
        auto_launch = {}
    return {
        "rl_slots": auto_launch.get("rl_slots", base_config.get("rl_slots", [0])),
        "ai_slots": auto_launch.get("ai_slots", base_config.get("ai_slots")),
        "alliances": auto_launch.get("alliances", base_config.get("alliances", [0, 1, 2, 3])),
        "health": base_config.get("health", 3),
        "random_maze": base_config.get("random_maze", True),
        "map_density": base_config.get("map_density", 1),
        "team_damage": base_config.get("team_damage", True),
        "time_scale": auto_launch.get("time_scale", 1.0),
    }


def _training_slots(
    running_welcome: dict[str, Any],
    env_config: dict[str, Any],
) -> tuple[int, ...]:
    layout = _background_launch_settings(env_config, running_welcome)
    candidates = (
        running_welcome.get("available_slots", [])
        if running_welcome
        else layout["rl_slots"]
    )
    if isinstance(candidates, str):
        candidates = candidates.split(",")
    available = set(_valid_slots(candidates))
    requested = env_config.get("action_slots")
    if requested is None:
        requested = env_config.get("slots", "auto")
    automatic = requested in (None, "auto")
    if automatic:
        selected = sorted(available)
    else:
        if isinstance(requested, str):
            requested = [item.strip() for item in requested.split(",") if item.strip()]
        try:
            if not isinstance(requested, (list, tuple)):
                raise ValueError
            selected = sorted(set(int(item) for item in requested))
        except (TypeError, ValueError) as exc:
            raise ValueError("slots 必须为 auto 或 0..3 的整数列表。") from exc
        missing = sorted(set(selected) - available)
        if missing:
            raise ValueError(f"指定的强化学习席位 {missing} 当前不可用。可用席位为 {sorted(available)}。")

    if not selected:
        raise ValueError("当前房间没有可用的强化学习席位。")
    alliances = _four_ints(layout["alliances"], [0, 1, 2, 3])
    if any(not 0 <= alliance < SLOT_COUNT for alliance in alliances):
        raise ValueError("alliances 的队伍编号必须在 0..3 范围内。")
    by_team: dict[str, list[int]] = {}
    for slot in selected:
        by_team.setdefault("ABCD"[alliances[slot]], []).append(slot)
    if not automatic and len(by_team) > 1:
        raise ValueError("显式选择的强化学习席位必须属于同一支队伍。")
    team = env_config.get("training_team")
    if team is None:
        team = min(by_team, key=lambda name: (-len(by_team[name]), name))
    else:
        team = str(team).strip().upper()
        if team not in by_team:
            raise ValueError(f"{team} 队没有可用的强化学习席位。可选队伍为 {', '.join(sorted(by_team))}。")
    env_config["training_team"] = team
    return tuple(by_team[team])


def _apply_action_slots(
    env_config: dict[str, Any],
    slots: list[int] | tuple[int, ...],
) -> tuple[int, ...]:
    """把已发现的席位固化为本轮训练的动作空间。"""
    valid_slots = _valid_slots(slots)
    if not valid_slots:
        raise ValueError("当前房间没有可用的强化学习席位。")
    try:
        max_agents = int(env_config.get("max_agents", SLOT_COUNT))
    except (TypeError, ValueError) as exc:
        raise ValueError("max_agents 必须是 1..4 的整数。") from exc
    if max_agents < 1 or max_agents > SLOT_COUNT:
        raise ValueError("max_agents 必须是 1..4 的整数。")
    if (
        len(valid_slots) > max_agents
        and (env_config.get("slots", "auto") not in (None, "auto") or env_config.get("action_slots") is not None)
    ):
        raise ValueError("指定的强化学习席位数量超过 max_agents。")
    selected = tuple(valid_slots[:max_agents])
    env_config["action_slots"] = list(selected)
    return selected


def _valid_slots(value: Any) -> list[int]:
    if not isinstance(value, (list, tuple)):
        return []
    slots: list[int] = []
    for item in value:
        try:
            slot = int(item)
        except (TypeError, ValueError):
            continue
        if 0 <= slot < SLOT_COUNT and slot not in slots:
            slots.append(slot)
    return slots


def _four_ints(value: Any, fallback: list[int]) -> list[int]:
    if not isinstance(value, (list, tuple)) or len(value) != SLOT_COUNT:
        return fallback.copy()
    try:
        return [int(item) for item in value]
    except (TypeError, ValueError):
        return fallback.copy()


def _load_yaml(path: Path) -> dict[str, Any]:
    value = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    if not isinstance(value, dict):
        raise ValueError("训练配置必须是 YAML 对象。")
    return value


def _resolve_path(value: str | Path) -> Path:
    path = Path(value).expanduser()
    if path.is_absolute():
        return path
    return (RL_ROOT / path).resolve()


def _resolve_env_paths(env_config: dict[str, Any]) -> None:
    for key in ("game_path", "log_dir"):
        value = env_config.get(key)
        if value:
            env_config[key] = str(_resolve_path(value))


if __name__ == "__main__":
    main()
