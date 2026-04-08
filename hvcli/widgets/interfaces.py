"""Панель интерфейсов выхода: NAT / OpenVPN / IVPN."""
from __future__ import annotations

from textual.widget import Widget
from textual.reactive import reactive
from rich.text import Text
from rich.table import Table
from rich.panel import Panel

from ..collector import GatewayData, IfaceStats


ROUTE_COLORS = {
    "nat":     "cyan",
    "openvpn": "green",
    "ivpn":    "magenta",
    "lan":     "blue",
    "":        "white",
}


def _fmt_rate(bps: float) -> str:
    if bps >= 1_048_576:
        return f"{bps/1_048_576:.1f}MB/s"
    if bps >= 1024:
        return f"{bps/1024:.1f}KB/s"
    return f"{bps:.0f}B/s"


def _fmt_bytes(b: int) -> str:
    if b >= 1_073_741_824:
        return f"{b/1_073_741_824:.1f}GB"
    if b >= 1_048_576:
        return f"{b/1_048_576:.1f}MB"
    if b >= 1024:
        return f"{b/1024:.1f}KB"
    return f"{b}B"


class InterfacesWidget(Widget):
    """Панель: состояние интерфейсов выхода."""

    data: reactive[GatewayData | None] = reactive(None)

    def render(self) -> Panel:
        d = self.data
        if d is None or not d.connected:
            err = d.error if d else "нет данных"
            body = Text(f"  Нет подключения к шлюзу\n  {err}", style="red")
            return Panel(body, title="[bold]Интерфейсы выхода[/bold]", border_style="red")

        cfg_ifaces = getattr(self.app, "config", None)
        target_names: set[str] = set()
        if cfg_ifaces:
            i = cfg_ifaces.interfaces
            target_names = {i.nat, i.openvpn, i.ivpn}

        table = Table.grid(padding=(0, 1))
        table.add_column(width=6)    # статус
        table.add_column(width=8)    # имя
        table.add_column(width=10)   # тип
        table.add_column(width=18)   # IP
        table.add_column(width=14)   # ↑ TX
        table.add_column(width=14)   # ↓ RX
        table.add_column(width=16)   # доп

        shown = [i for i in d.interfaces if not target_names or i.name in target_names]
        if not shown:
            shown = [i for i in d.interfaces if i.vpn_type in ("nat", "openvpn", "ivpn")]

        for iface in shown:
            color = ROUTE_COLORS.get(iface.vpn_type, "white")
            if iface.up:
                status = Text("● UP", style=f"bold {color}")
            else:
                status = Text("○ DOWN", style="dim red")

            extra = ""
            if not iface.up and iface.vpn_type in ("openvpn", "ivpn"):
                extra = "[yellow]reconnecting...[/yellow]"

            table.add_row(
                status,
                Text(iface.name, style=color),
                Text(f"[{iface.label}]", style=f"dim {color}"),
                Text(iface.ip or "—", style="white"),
                Text(f"↑{_fmt_rate(iface.tx_rate)}", style="green"),
                Text(f"↓{_fmt_rate(iface.rx_rate)}", style="blue"),
                Text(extra) if extra else Text(""),
            )

        if not shown:
            table.add_row(
                Text("—", style="dim"), Text("нет данных", style="dim"),
                Text(""), Text(""), Text(""), Text(""), Text(""),
            )

        ip_fwd = Text(
            f"  ip_forward: {'ON' if d.ip_forward else 'OFF'}",
            style="green" if d.ip_forward else "red",
        )

        from rich.console import Group as RGroup
        body = RGroup(table, ip_fwd)
        return Panel(body, title="[bold cyan]Интерфейсы выхода[/bold cyan]", border_style="cyan")
