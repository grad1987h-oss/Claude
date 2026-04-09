"""Сбор данных со шлюза по SSH для отображения в TUI."""
from __future__ import annotations

import re
import threading
import time
from dataclasses import dataclass, field
from typing import Optional

from .config import Config
from .ssh import PersistentSSH, CmdResult

TABLE_MAP = {"100": "nat", "101": "openvpn", "102": "ivpn",
             "hvcli_nat": "nat", "hvcli_openvpn": "openvpn", "hvcli_ivpn": "ivpn"}
TABLE_ID_MAP = {"nat": "100", "openvpn": "101", "ivpn": "102"}


@dataclass
class IfaceStats:
    name: str
    ip: str = ""
    up: bool = False
    rx_bytes: int = 0
    tx_bytes: int = 0
    rx_rate: float = 0.0   # байт/с (вычисляется между опросами)
    tx_rate: float = 0.0
    vpn_type: str = ""     # "nat" / "openvpn" / "ivpn" / ""
    label: str = ""


@dataclass
class VMInfo:
    ip: str
    mac: str = ""
    hostname: str = ""
    active: bool = True
    route: str = "nat"          # nat / openvpn / ivpn
    rx_bytes: int = 0
    tx_bytes: int = 0
    rx_rate: float = 0.0
    tx_rate: float = 0.0


@dataclass
class ConnEntry:
    proto: str
    src_ip: str
    dst_ip: str
    dst_port: str
    state: str
    bytes_: int = 0


@dataclass
class GatewayData:
    connected: bool = False
    error: str = ""
    interfaces: list[IfaceStats] = field(default_factory=list)
    vms: list[VMInfo] = field(default_factory=list)
    connections: list[ConnEntry] = field(default_factory=list)
    ip_forward: bool = False
    timestamp: float = 0.0


class DataCollector:
    """Периодически собирает данные со шлюза в фоновом потоке."""

    def __init__(self, config: Config) -> None:
        self._config = config
        self._ssh = PersistentSSH(config.gateway)
        self._data = GatewayData()
        self._lock = threading.Lock()
        self._thread: Optional[threading.Thread] = None
        self._stop_event = threading.Event()
        # Предыдущие значения для расчёта скорости
        self._prev_iface_bytes: dict[str, tuple[int, int]] = {}
        self._prev_vm_bytes: dict[str, tuple[int, int]] = {}
        self._prev_time: float = 0.0

    @property
    def data(self) -> GatewayData:
        with self._lock:
            return self._data

    def start(self) -> None:
        self._stop_event.clear()
        self._thread = threading.Thread(target=self._loop, daemon=True, name="hvcli-collector")
        self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread:
            self._thread.join(timeout=5)
        self._ssh.close()

    def apply_route(self, vm_ip: str, route: str) -> bool:
        """Применить маршрут для ВМ на шлюзе и в /etc/hvcli/routes.conf."""
        table_id = TABLE_ID_MAP.get(route, "100")

        # Удаляем старые правила для этого IP
        self._ssh.sudo(f"ip rule del from {vm_ip} 2>/dev/null || true")

        # Добавляем новое правило
        result = self._ssh.sudo(f"ip rule add from {vm_ip} lookup {table_id}")
        if not result.ok:
            return False

        # Персистентность: обновляем /etc/hvcli/routes.conf
        # Читаем, фильтруем старую запись, добавляем новую
        read_r = self._ssh.sudo("cat /etc/hvcli/routes.conf 2>/dev/null || echo ''")
        lines = [l for l in read_r.stdout.splitlines() if l.strip() and not l.startswith(vm_ip)]
        lines.append(f"{vm_ip}  {table_id}")
        new_content = "\n".join(lines) + "\n"
        # Записываем через printf + tee (безопаснее чем echo с одинарными кавычками)
        import base64
        encoded = base64.b64encode(new_content.encode()).decode()
        self._ssh.sudo(f"bash -c 'echo {encoded} | base64 -d | tee /etc/hvcli/routes.conf > /dev/null'")

        return True

    def _loop(self) -> None:
        interval = self._config.routing.refresh_interval
        while not self._stop_event.is_set():
            try:
                data = self._collect()
            except Exception as e:
                data = GatewayData(connected=False, error=str(e), timestamp=time.time())
            with self._lock:
                self._data = data
            self._stop_event.wait(timeout=interval)

    def _collect(self) -> GatewayData:
        now = time.time()
        elapsed = now - self._prev_time if self._prev_time else 1.0

        # Пакетный запрос всех нужных данных
        commands = [
            "ip -s link show",
            "ip addr show",
            "ip neigh show",
            "ip rule list",
            "sudo conntrack -L 2>/dev/null | head -200",
            "cat /proc/sys/net/ipv4/ip_forward",
            "cat /proc/net/dev",
            "sudo wg show all 2>/dev/null || true",
            f"systemctl is-active openvpn@{self._config.vpn.openvpn_config} 2>/dev/null || echo inactive",
        ]
        results = {}
        for cmd in commands:
            results[cmd] = self._ssh.run(cmd)

        if self._ssh.last_error:
            return GatewayData(connected=False, error=self._ssh.last_error, timestamp=now)

        # Парсим интерфейсы
        ifaces = self._parse_interfaces(
            results[commands[0]].stdout,
            results[commands[1]].stdout,
            results[commands[6]].stdout,
            elapsed,
        )

        # Обновляем типы VPN на интерфейсах
        cfg = self._config.interfaces
        vpn_map = {cfg.nat: "nat", cfg.openvpn: "openvpn", cfg.ivpn: "ivpn", cfg.lan: "lan"}
        label_map = {cfg.nat: "NAT", cfg.openvpn: "OpenVPN", cfg.ivpn: "IVPN", cfg.lan: "LAN"}
        ovpn_active = results[commands[8]].stdout.strip() == "active"
        wg_output = results[commands[7]].stdout

        for iface in ifaces:
            iface.vpn_type = vpn_map.get(iface.name, "")
            iface.label = label_map.get(iface.name, iface.name)
            if iface.name == cfg.openvpn and not ovpn_active:
                iface.up = False
            if iface.name == cfg.ivpn and not wg_output.strip():
                iface.up = False

        # Парсим ARP → активные ВМ
        ip_rules = results[commands[3]].stdout
        vms = self._parse_vms(
            results[commands[2]].stdout,
            ip_rules,
            results[commands[6]].stdout,
            elapsed,
        )

        # Парсим conntrack
        connections = self._parse_conntrack(results[commands[4]].stdout)

        ip_forward = results[commands[5]].stdout.strip() == "1"

        self._prev_time = now
        return GatewayData(
            connected=True,
            interfaces=ifaces,
            vms=vms,
            connections=connections,
            ip_forward=ip_forward,
            timestamp=now,
        )

    # ─── Парсеры ────────────────────────────────────────────────────────────

    def _parse_interfaces(
        self, link_out: str, addr_out: str, netdev_out: str, elapsed: float
    ) -> list[IfaceStats]:
        # Из ip -s link: имя + UP-флаг + rx/tx байты
        ifaces: dict[str, IfaceStats] = {}

        # ip link: строки вида "2: enp1s0: <...LOWER_UP...>"
        cur_name = ""
        rx_next = False
        tx_next = False
        line_idx = 0
        lines = link_out.splitlines()

        for i, line in enumerate(lines):
            m = re.match(r"^\d+:\s+(\S+):", line)
            if m:
                cur_name = m.group(1).rstrip("@").split("@")[0]
                up = "LOWER_UP" in line or "UP" in line
                ifaces[cur_name] = IfaceStats(name=cur_name, up=up)
                rx_next = False
                tx_next = False
                continue
            # Строки статистики идут после "RX:" и "TX:" заголовков
            if cur_name and "RX:" in line:
                rx_next = True
                continue
            if cur_name and "TX:" in line:
                tx_next = True
                continue
            if cur_name and rx_next:
                parts = line.split()
                if parts:
                    try:
                        ifaces[cur_name].rx_bytes = int(parts[0])
                    except ValueError:
                        pass
                rx_next = False
                continue
            if cur_name and tx_next:
                parts = line.split()
                if parts:
                    try:
                        ifaces[cur_name].tx_bytes = int(parts[0])
                    except ValueError:
                        pass
                tx_next = False
                continue

        # /proc/net/dev для скоростей (более надёжно)
        for line in netdev_out.splitlines():
            if ":" not in line:
                continue
            name, rest = line.split(":", 1)
            name = name.strip()
            parts = rest.split()
            if len(parts) < 9:
                continue
            try:
                rx = int(parts[0])
                tx = int(parts[8])
            except (ValueError, IndexError):
                continue
            if name not in ifaces:
                ifaces[name] = IfaceStats(name=name)
            ifaces[name].rx_bytes = rx
            ifaces[name].tx_bytes = tx

            prev = self._prev_iface_bytes.get(name)
            if prev and elapsed > 0:
                ifaces[name].rx_rate = max(0, (rx - prev[0]) / elapsed)
                ifaces[name].tx_rate = max(0, (tx - prev[1]) / elapsed)
            self._prev_iface_bytes[name] = (rx, tx)

        # IP-адреса из ip addr
        cur = ""
        for line in addr_out.splitlines():
            m = re.match(r"^\d+:\s+(\S+):", line)
            if m:
                cur = m.group(1).split("@")[0]
            elif cur and "inet " in line:
                m2 = re.search(r"inet (\S+)", line)
                if m2 and cur in ifaces:
                    ifaces[cur].ip = m2.group(1)

        # Отфильтровываем lo и vnet*
        result = [
            v for k, v in ifaces.items()
            if k not in ("lo",) and not k.startswith("vnet")
        ]
        return sorted(result, key=lambda x: x.name)

    def _parse_vms(
        self, neigh_out: str, rules_out: str, netdev_out: str, elapsed: float
    ) -> list[VMInfo]:
        # ARP-таблица: активные соседи
        vms: dict[str, VMInfo] = {}
        lan_cidr = self._config.interfaces.lan

        for line in neigh_out.splitlines():
            parts = line.split()
            if len(parts) < 4:
                continue
            ip = parts[0]
            # Фильтруем только LAN-адреса (192.168.10.x)
            if not ip.startswith("192.168."):
                continue
            # Исключаем IP самого шлюза
            if ip == self._config.gateway.host:
                continue
            state = parts[-1] if parts else ""
            active = state not in ("FAILED", "INCOMPLETE")
            mac = ""
            for p in parts:
                if re.match(r"([0-9a-f]{2}:){5}[0-9a-f]{2}", p, re.I):
                    mac = p
                    break
            vms[ip] = VMInfo(ip=ip, mac=mac, active=active)

        # Правила маршрутизации: ip rule list
        # Формат: "32765:	from 192.168.10.10 lookup 102"
        for line in rules_out.splitlines():
            m = re.search(r"from (\S+) lookup (\S+)", line)
            if not m:
                continue
            ip, table = m.group(1), m.group(2)
            route = TABLE_MAP.get(table, "nat")
            if ip in vms:
                vms[ip].route = route
            elif re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
                vms[ip] = VMInfo(ip=ip, active=False, route=route)

        # Применяем политики из конфига для незарегистрированных
        for vm_name, route in self._config.routing.policies.items():
            for vm in vms.values():
                if vm.ip == vm_name or vm.hostname == vm_name:
                    vm.route = route

        return sorted(vms.values(), key=lambda x: x.ip)

    def _parse_conntrack(self, ct_out: str) -> list[ConnEntry]:
        entries = []
        lan_prefix = "192.168.10."

        for line in ct_out.splitlines():
            if not line or line.startswith("#") or "conntrack" in line.lower():
                continue
            parts = line.split()
            if len(parts) < 4:
                continue

            proto = parts[0] if parts else "?"
            state = ""
            src = dst = sport = dport = ""
            bytes_ = 0

            # Парсим key=value пары
            kv: dict[str, str] = {}
            for p in parts:
                if "=" in p:
                    k, v = p.split("=", 1)
                    kv[k] = v

            src = kv.get("src", "")
            dst = kv.get("dst", "")
            sport = kv.get("sport", "")
            dport = kv.get("dport", "")
            state = kv.get("state", "")

            # Только исходящие от LAN ВМ
            if not src.startswith(lan_prefix):
                continue
            # Исключаем внутренние (dst тоже в LAN)
            if dst.startswith(lan_prefix):
                continue

            try:
                bytes_ = int(kv.get("bytes", 0))
            except ValueError:
                bytes_ = 0

            entries.append(ConnEntry(
                proto=proto,
                src_ip=src,
                dst_ip=dst,
                dst_port=dport,
                state=state,
                bytes_=bytes_,
            ))

        # Топ по байтам, не более 100 записей
        entries.sort(key=lambda e: e.bytes_, reverse=True)
        return entries[:100]
