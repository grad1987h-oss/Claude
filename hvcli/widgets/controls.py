"""Панель управления маршрутизацией — смена маршрута ВМ на лету."""
from __future__ import annotations

from textual.widget import Widget
from textual.reactive import reactive
from textual.message import Message
from rich.text import Text
from rich.table import Table
from rich.panel import Panel

from ..collector import GatewayData, VMInfo

ROUTES = ["nat", "openvpn", "ivpn"]
ROUTE_LABELS = {"nat": "NAT", "openvpn": "OpenVPN", "ivpn": "IVPN"}
ROUTE_COLORS = {"nat": "cyan", "openvpn": "green", "ivpn": "magenta"}


class RouteChanged(Message):
    """Сообщение: пользователь запросил смену маршрута."""
    def __init__(self, vm_ip: str, route: str) -> None:
        super().__init__()
        self.vm_ip = vm_ip
        self.route = route


class ControlsWidget(Widget):
    """Панель управления: выбор ВМ и маршрута, применение."""

    data: reactive[GatewayData | None] = reactive(None)

    # Индексы выбранных позиций
    vm_index: reactive[int] = reactive(0)
    route_index: reactive[int] = reactive(0)
    status_msg: reactive[str] = reactive("")

    def render(self) -> Panel:
        d = self.data
        vms = d.vms if d and d.connected else []
        active_vms = [vm for vm in vms if vm.active]

        vm_parts = []
        for i, vm in enumerate(active_vms):
            label = vm.ip
            if i == self.vm_index % max(len(active_vms), 1):
                vm_parts.append(f"[reverse bold white] {label} [/reverse bold white]")
            else:
                vm_parts.append(f"[dim] {label} [/dim]")

        route_parts = []
        for i, r in enumerate(ROUTES):
            color = ROUTE_COLORS[r]
            if i == self.route_index % len(ROUTES):
                route_parts.append(f"[reverse bold {color}] {ROUTE_LABELS[r]} [/reverse bold {color}]")
            else:
                route_parts.append(f"[dim {color}] {ROUTE_LABELS[r]} [/dim {color}]")

        vm_str   = "  ".join(vm_parts) if vm_parts else "[dim]нет ВМ[/dim]"
        route_str = "  ".join(route_parts)

        lines = [
            f"  ВМ:      {vm_str}",
            f"  Маршрут: {route_str}",
            "",
            "  [dim]←→[/dim] выбор ВМ   [dim]Tab[/dim] выбор маршрута   "
            "[bold yellow][F5][/bold yellow] применить   [bold red][Q][/bold red] выход",
        ]

        if self.status_msg:
            style = "green" if "✔" in self.status_msg else "red"
            lines.append(f"\n  [{style}]{self.status_msg}[/{style}]")

        body = Text.from_markup("\n".join(lines))
        return Panel(
            body,
            title="[bold white]Управление маршрутами[/bold white]",
            border_style="white",
        )

    # ── Навигация ────────────────────────────────────────────────────────────

    def select_prev_vm(self) -> None:
        d = self.data
        count = len([v for v in d.vms if v.active]) if d else 0
        if count > 0:
            self.vm_index = (self.vm_index - 1) % count

    def select_next_vm(self) -> None:
        d = self.data
        count = len([v for v in d.vms if v.active]) if d else 0
        if count > 0:
            self.vm_index = (self.vm_index + 1) % count

    def next_route(self) -> None:
        self.route_index = (self.route_index + 1) % len(ROUTES)

    def selected_vm(self) -> VMInfo | None:
        d = self.data
        if not d:
            return None
        active = [v for v in d.vms if v.active]
        if not active:
            return None
        idx = self.vm_index % len(active)
        return active[idx]

    def selected_route(self) -> str:
        return ROUTES[self.route_index % len(ROUTES)]

    def apply(self) -> None:
        vm = self.selected_vm()
        if vm is None:
            self.status_msg = "✗ Нет активных ВМ"
            return
        route = self.selected_route()
        self.post_message(RouteChanged(vm.vm_ip if hasattr(vm, "vm_ip") else vm.ip, route))

    def set_status(self, msg: str) -> None:
        self.status_msg = msg
        self.refresh()
