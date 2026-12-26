"""加载模型并评估训练结果。"""

from __future__ import annotations

import argparse
import copy
import json
from pathlib import Path
from typing import Any

import yaml


RL_ROOT = Path(__file__).resolve().parents[1]


def main() -> None:
    parser = argparse.ArgumentParser(description="评估坦克动动荡 PPO 模型")
    parser.add_argument("--config", default="configs/evaluate.yaml")
    parser.add_argument("--model", default=None)
    parser.add_argument("--episodes", type=int, default=None)
    parser.add_argument("--training-team", type=str.upper, choices=("A", "B", "C", "D"), help="指定 PPO 控制的队伍")
    parser.add_argument("--output", default=None)
    parser.add_argument("--mode", choices=("both", "deterministic", "stochastic"), default=None)
    parser.add_argument("--seed", type=int, default=None, help="固定评估场景序列的起始种子")
    parser.add_argument("--no-launch", action="store_true", help="连接已经运行的游戏（默认行为）")
    parser.add_argument("--launch", action="store_true", help="按配置自动启动 Godot 本地对局")
    args = parser.parse_args()

    config_path = _resolve_path(args.config)
    config = _load_yaml(config_path)
    env_config = copy.deepcopy(config.get("env", {}))
    eval_config = copy.deepcopy(config.get("evaluation", {}))
    if args.launch:
        env_config["launch_game"] = True
    elif args.no_launch:
        env_config["launch_game"] = False
    if args.training_team is not None:
        env_config["training_team"] = args.training_team
    _resolve_env_paths(env_config)

    from stable_baselines3 import PPO
    from stable_baselines3.common.utils import set_random_seed

    from .metrics import summarize_metrics
    from .multi_env import TankRLMultiEnv
    from .train import _apply_action_slots, _build_env_configs, _read_running_game, _training_slots

    default_model = eval_config.get("model_path", "models/ppo_tank_multi.zip")
    model_path = _resolve_path(args.model or default_model)
    episodes = args.episodes if args.episodes is not None else int(eval_config.get("episodes", 10))
    base_seed = args.seed if args.seed is not None else int(eval_config.get("seed", 10000))
    if episodes < 1 or base_seed < 0 or base_seed + episodes - 1 > 2147483647:
        raise ValueError("评估局数必须为正数，场景种子必须在 0..2147483647 范围内。")
    mode = args.mode or eval_config.get("mode", "both")
    if mode not in {"both", "deterministic", "stochastic"}:
        raise ValueError("未知评估模式。")
    modes = ("deterministic", "stochastic") if mode == "both" else (mode,)
    output_path = _resolve_path(args.output or eval_config.get("output", "evaluation.json"))
    launch_game = bool(env_config.get("launch_game", False))
    running_welcome = {} if launch_game else _read_running_game(env_config)
    slots = _apply_action_slots(
        env_config,
        _training_slots(running_welcome, env_config),
    )
    print(f"PPO 评估队伍：{env_config['training_team']} 队，受控席位：{slots}")
    worker_config = _build_env_configs(
        env_config, 1, launch_game=launch_game, running_welcome=running_welcome
    )[0]
    env = TankRLMultiEnv(worker_config)
    records: list[dict[str, Any]] = []
    try:
        model = PPO.load(str(model_path), env=env, device=eval_config.get("device", "auto"))
        for policy_mode in modes:
            for episode in range(episodes):
                scenario_seed = base_seed + episode
                set_random_seed(scenario_seed)
                observation, _ = env.reset(seed=scenario_seed)
                actual_seed = int((env.last_state or {}).get("match", {}).get("map_seed", -1))
                if actual_seed != scenario_seed:
                    raise RuntimeError("游戏未应用评估种子，请重新启动更新后的 Godot 游戏。")
                total_reward = 0.0
                steps = 0
                terminated = False
                truncated = False
                while not (terminated or truncated):
                    action, _ = model.predict(observation, deterministic=policy_mode == "deterministic")
                    observation, reward, terminated, truncated, info = env.step(action)
                    total_reward += float(reward)
                    steps += 1
                state = env.last_state or {}
                match = state.get("match", {})
                records.append({
                    "mode": policy_mode,
                    "seed": scenario_seed,
                    "map_seed": match.get("map_seed"),
                    "episode": episode + 1,
                    "steps": steps,
                    "return": total_reward,
                    "round": match.get("round"),
                    "scores": match.get("scores", []),
                    "round_result": match.get("round_result", ""),
                    "statistics": match.get("statistics", []),
                    "behavior_metrics": info.get("behavior_metrics", {}),
                    "terminated": terminated,
                    "truncated": truncated,
                })
                print(json.dumps(records[-1], ensure_ascii=False))
        summaries = {}
        for policy_mode in modes:
            selected = [item for item in records if item["mode"] == policy_mode]
            summaries[policy_mode] = {
                "episodes": len(selected),
                "mean_return": sum(item["return"] for item in selected) / len(selected),
                "mean_steps": sum(item["steps"] for item in selected) / len(selected),
                "metrics": summarize_metrics(item["behavior_metrics"] for item in selected),
            }
        summary = {
            "episodes": len(records),
            "mean_return": sum(item["return"] for item in records) / len(records),
            "mean_steps": sum(item["steps"] for item in records) / len(records),
            "model": str(model_path),
            "scenario_seeds": list(range(base_seed, base_seed + episodes)),
            "game_config": env.training_config,
            "modes": summaries,
            "records": records,
        }
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"评估结果已写入 {output_path}")
    finally:
        env.close()


def _load_yaml(path: Path) -> dict[str, Any]:
    value = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    if not isinstance(value, dict):
        raise ValueError("评估配置必须是 YAML 对象。")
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
