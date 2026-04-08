"""Панель сетей и активных ВМ."""
from __future__ import annotations

from textual.widget import Widget
from textual.reactive import reactive
from rich.text import Text
from rich.table import Table
from rich.panel import Panel

from ..collector import GatewayData, VMInfo

ROUTE_COLORS = {
    "nat":     "cyan",
    "openvpn": "green",
    "ivpn":    "magenta",
}

ROUTE_LABELS = {
    "nat":     "NAT",
    "openvpn": "OpenVPN",
    "ivpn":    "IVPN",
}


def _fmt_rate(bps: float) -> str:
    if bps >= 1_048_576:
        return f"{bps/1_048_576:.1f}MB/s"
    if bps >= 1024:
        return f"{bps/1024:.1f}KB/s"
    return f"{bps:.0f}B/s"


class NetworksWidget(Widget):
    """Панель: сети и ВМ с маршрутами и трафиком."""

    data: reactive[GatewayData | None] = reactive(None)

    def render(self) -> Panel:
        d = self.data
        if d is None or not d.connected:
            body = Text("  Нет данных", style="dim")
            return Panel(body, title="[bold]Сети и ВМ[/bold]", border_style="yellow")

        table = Table.grid(padding=(0, 1))
        table.add_column(width=4)    # статус
        table.add_column(width=18)   # IP
        table.add_column(width=10)   # маршрут
        table.add_column(width=14)   # ↑ TX
        table.add_column(width=14)   # ↓ RX
        table.add_column(width=18)   # hostname / MAC

        if not d.vms:
            table.add_row(
                Text("—"),
                Text("Нет активных ВМ", style="dim"),
                Text(""), Text(""), Text(""), Text(""),
            )
        else:
            for vm in d.vms:
                color = ROUTE_COLORS.get(vm.route, "white")
                route_label = ROUTE_LABELS.get(vm.route, vm.route)

                if vm.active:
                    status = Text("●", style=f"bold {color}")
                else:
                    status = Text("○", style="dim")

                ip_txt = Text(vm.ip, style="white" if vm.active else "dim")
                route_txt = Text(f"→ {route_label}", style=f"bold {color}" if vm.active else "dim")

                if vm.active:
                    tx = Text(f"↑{_fmt_rate(vm.tx_rate)}", style="green")
                    rx = Text(f"↓{_fmt_rate(vm.rx_rate)}", style="blue")
                else:
                    tx = Text("OFFLINE", style="dim red")
                    rx = Text("")

                extra = vm.hostname or (vm.mac[:11] if vm.mac else "")
                extra_txt = Text(extra, style="dim")

                table.add_row(status, ip_txt, route_txt, tx, rx, extra_txt)

        return Panel(
            table,
            title="[bold yellow]Сети и ВМ[/bold yellow]",
            border_style="yellow",
        )
