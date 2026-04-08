"""Загрузка и валидация конфигурации hvcli из YAML-файла."""
from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

import yaml

DEFAULT_CONFIG_PATH = Path("~/.config/hvcli/config.yaml").expanduser()


@dataclass
class GatewayConfig:
    host: str
    user: str = "ubuntu"
    identity_file: str = "~/.ssh/id_ed25519"
    port: int = 22
    ssh_timeout: int = 10
    cmd_timeout: int = 15


@dataclass
class InterfacesConfig:
    nat: str = "enp1s0"
    openvpn: str = "tun0"
    ivpn: str = "wg0"
    lan: str = "enp7s0"


@dataclass
class RoutingConfig:
    refresh_interval: int = 3
    policies: dict[str, str] = field(default_factory=dict)


@dataclass
class VpnConfig:
    openvpn_config: str = ""
    wireguard_if: str = "wg0"
    health_check_ip: str = "8.8.8.8"


@dataclass
class Config:
    gateway: GatewayConfig
    interfaces: InterfacesConfig = field(default_factory=InterfacesConfig)
    routing: RoutingConfig = field(default_factory=RoutingConfig)
    vpn: VpnConfig = field(default_factory=VpnConfig)
    _path: Path = field(default=DEFAULT_CONFIG_PATH, repr=False)


class ConfigError(Exception):
    pass


def load(path: Optional[Path] = None) -> Config:
    cfg_path = path or DEFAULT_CONFIG_PATH

    if not cfg_path.exists():
        raise ConfigError(
            f"Конфиг не найден: {cfg_path}\n"
            f"Скопируйте config.example.yaml в {cfg_path} и заполните."
        )

    with open(cfg_path) as f:
        raw = yaml.safe_load(f) or {}

    try:
        gw_raw = raw.get("gateway", {})
        if not gw_raw.get("host"):
            raise ConfigError("gateway.host не задан в конфиге")

        gw = GatewayConfig(
            host=gw_raw["host"],
            user=gw_raw.get("user", "ubuntu"),
            identity_file=gw_raw.get("identity_file", "~/.ssh/id_ed25519"),
            port=int(gw_raw.get("port", 22)),
            ssh_timeout=int(gw_raw.get("ssh_timeout", 10)),
            cmd_timeout=int(gw_raw.get("cmd_timeout", 15)),
        )

        ifaces_raw = raw.get("interfaces", {})
        ifaces = InterfacesConfig(
            nat=ifaces_raw.get("nat", "enp1s0"),
            openvpn=ifaces_raw.get("openvpn", "tun0"),
            ivpn=ifaces_raw.get("ivpn", "wg0"),
            lan=ifaces_raw.get("lan", "enp7s0"),
        )

        routing_raw = raw.get("routing", {})
        routing = RoutingConfig(
            refresh_interval=int(routing_raw.get("refresh_interval", 3)),
            policies=routing_raw.get("policies") or {},
        )

        vpn_raw = raw.get("vpn", {})
        vpn = VpnConfig(
            openvpn_config=vpn_raw.get("openvpn_config", ""),
            wireguard_if=vpn_raw.get("wireguard_if", "wg0"),
            health_check_ip=vpn_raw.get("health_check_ip", "8.8.8.8"),
        )

    except (KeyError, TypeError, ValueError) as e:
        raise ConfigError(f"Ошибка в конфиге: {e}") from e

    return Config(
        gateway=gw,
        interfaces=ifaces,
        routing=routing,
        vpn=vpn,
        _path=cfg_path,
    )


def save_policy(config: Config, vm_name: str, route: str) -> None:
    """Обновляет политику маршрутизации для ВМ и сохраняет конфиг."""
    config.routing.policies[vm_name] = route

    cfg_path = config._path
    if not cfg_path.exists():
        return

    with open(cfg_path) as f:
        raw = yaml.safe_load(f) or {}

    if "routing" not in raw:
        raw["routing"] = {}
    if "policies" not in raw["routing"]:
        raw["routing"]["policies"] = {}

    raw["routing"]["policies"][vm_name] = route

    with open(cfg_path, "w") as f:
        yaml.dump(raw, f, allow_unicode=True, default_flow_style=False)
