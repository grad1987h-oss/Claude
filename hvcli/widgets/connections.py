"""Панель мониторинга соединений (conntrack) — куда ходят ВМ."""
from __future__ import annotations

from textual.widget import Widget
from textual.reactive import reactive
from rich.text import Text
from rich.table import Table
from rich.panel import Panel

from ..collector import GatewayData, ConnEntry

PROTO_COLORS = {
    "tcp":  "cyan",
    "udp":  "yellow",
    "icmp": "blue",
}

STATE_COLORS = {
    "ESTABLISHED": "green",
    "TIME_WAIT":   "yellow",
    "CLOSE_WAIT":  "yellow",
    "SYN_SENT":    "cyan",
    "FIN_WAIT":    "dim",
    "CLOSE":       "dim red",
    "":            "dim",
}


def _fmt_bytes(b: int) -> str:
    if b >= 1_073_741_824:
        return f"{b/1_073_741_824:.1f}GB"
    if b >= 1_048_576:
        return f"{b/1_048_576:.1f}MB"
    if b >= 1024:
        return f"{b/1024:.1f}KB"
    return f"{b}B"


class ConnectionsWidget(Widget):
    """Панель: conntrack — активные соединения ВМ."""

    data: reactive[GatewayData | None] = reactive(None)
    filter_ip: reactive[str] = reactive("")   # фильтр по src IP ВМ

    def render(self) -> Panel:
        d = self.data
        if d is None or not d.connected:
            body = Text("  Нет данных", style="dim")
            return Panel(body, title="[bold]Соединения[/bold]", border_style="green")

        conns = d.connections
        if self.filter_ip:
            conns = [c for c in conns if c.src_ip == self.filter_ip]

        title_suffix = f" [dim]({self.filter_ip})[/dim]" if self.filter_ip else f" [dim]({len(conns)})[/dim]"

        table = Table.grid(padding=(0, 1))
        table.add_column(width=16)   # src IP (ВМ)
        table.add_column(width=6)    # proto
        table.add_column(width=18)   # dst IP
        table.add_column(width=6)    # port
        table.add_column(width=13)   # state
        table.add_column(width=8)    # bytes

        if not conns:
            table.add_row(
                Text("—"), Text("нет соединений", style="dim"),
                Text(""), Text(""), Text(""), Text(""),
            )
        else:
            # Показываем до 12 записей (панель ограничена высотой)
            for entry in conns[:12]:
                proto_color = PROTO_COLORS.get(entry.proto.lower(), "white")
                state_color = STATE_COLORS.get(entry.state, "dim")

                # Сокращаем dst IP если очень длинный
                dst = entry.dst_ip
                if len(dst) > 15:
                    dst = dst[:15]

                table.add_row(
                    Text(entry.src_ip, style="white"),
                    Text(entry.proto.upper(), style=proto_color),
                    Text(dst, style="dim white"),
                    Text(entry.dst_port or "—", style="dim"),
                    Text(entry.state or "—", style=state_color),
                    Text(_fmt_bytes(entry.bytes_) if entry.bytes_ else "—", style="dim"),
                )

            if len(conns) > 12:
                table.add_row(
                    Text(""), Text(""), Text(""),
                    Text(""), Text(""),
                    Text(f"… ещё {len(conns)-12}", style="dim"),
                )

        return Panel(
            table,
            title=f"[bold green]Соединения (conntrack){title_suffix}[/bold green]",
            border_style="green",
        )
