"""Textual TUI-приложение hvcli — btop-стиль монитор шлюза."""
from __future__ import annotations

import asyncio
import threading
import time
from typing import Optional

from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.widgets import Footer, Header, Static
from textual.containers import Vertical, Horizontal

from .collector import DataCollector, GatewayData
from .config import Config, save_policy
from .widgets.interfaces import InterfacesWidget
from .widgets.networks import NetworksWidget
from .widgets.connections import ConnectionsWidget
from .widgets.controls import ControlsWidget, RouteChanged

CSS = """
Screen {
    layout: vertical;
}

#top-row {
    layout: horizontal;
    height: 12;
}

#interfaces {
    width: 1fr;
    height: 100%;
}

#networks {
    width: 1fr;
    height: 100%;
}

#connections {
    height: 16;
}

#controls {
    height: 8;
}

#status-bar {
    height: 1;
    background: $surface;
    color: $text-muted;
    padding: 0 1;
}
"""


class HvcliApp(App):
    """Главное TUI-приложение."""

    CSS = CSS
    TITLE = "hvcli — Gateway Monitor"
    BINDINGS = [
        Binding("q", "quit", "Выход", show=True),
        Binding("left", "prev_vm", "← ВМ", show=False),
        Binding("right", "next_vm", "→ ВМ", show=False),
        Binding("tab", "next_route", "Маршрут", show=True),
        Binding("f5", "apply_route", "F5 Применить", show=True),
        Binding("f1", "show_help", "F1 Справка", show=True),
        Binding("r", "refresh", "Обновить", show=False),
    ]

    def __init__(self, config: Config) -> None:
        super().__init__()
        self.config = config
        self._collector = DataCollector(config)
        self._update_timer: Optional[asyncio.TimerHandle] = None

    # ── Сборка UI ─────────────────────────────────────────────────────────────

    def compose(self) -> ComposeResult:
        yield Header(show_clock=True)
        with Horizontal(id="top-row"):
            yield InterfacesWidget(id="interfaces")
            yield NetworksWidget(id="networks")
        yield ConnectionsWidget(id="connections")
        yield ControlsWidget(id="controls")
        yield Static("", id="status-bar")
        yield Footer()

    # ── Жизненный цикл ────────────────────────────────────────────────────────

    def on_mount(self) -> None:
        self._collector.start()
        self._schedule_refresh()

    def on_unmount(self) -> None:
        self._collector.stop()

    def _schedule_refresh(self) -> None:
        interval = self.config.routing.refresh_interval
        self._update_timer = self.set_interval(interval, self._refresh_data)

    # ── Обновление данных ─────────────────────────────────────────────────────

    def _refresh_data(self) -> None:
        data = self._collector.data

        interfaces = self.query_one("#interfaces", InterfacesWidget)
        networks   = self.query_one("#networks", NetworksWidget)
        connections = self.query_one("#connections", ConnectionsWidget)
        controls   = self.query_one("#controls", ControlsWidget)
        status_bar = self.query_one("#status-bar", Static)

        interfaces.data = data
        networks.data   = data
        connections.data = data
        controls.data   = data

        interfaces.refresh()
        networks.refresh()
        connections.refresh()
        controls.refresh()

        # Статусная строка
        if data.connected:
            ts = time.strftime("%H:%M:%S", time.localtime(data.timestamp))
            vm_count = sum(1 for v in data.vms if v.active)
            status_bar.update(
                f" Шлюз: [green]●[/green] {self.config.gateway.host}  "
                f"ВМ: {vm_count}  "
                f"Соединений: {len(data.connections)}  "
                f"Обновлено: {ts}"
            )
        else:
            status_bar.update(
                f" Шлюз: [red]✗[/red] {data.error or 'нет подключения'}"
            )

    # ── Обработчики клавиш ────────────────────────────────────────────────────

    def action_prev_vm(self) -> None:
        self.query_one("#controls", ControlsWidget).select_prev_vm()
        self.query_one("#controls", ControlsWidget).refresh()

    def action_next_vm(self) -> None:
        self.query_one("#controls", ControlsWidget).select_next_vm()
        self.query_one("#controls", ControlsWidget).refresh()

    def action_next_route(self) -> None:
        ctrl = self.query_one("#controls", ControlsWidget)
        ctrl.next_route()
        # Синхронизируем фильтр соединений с выбранной ВМ
        vm = ctrl.selected_vm()
        conns = self.query_one("#connections", ConnectionsWidget)
        conns.filter_ip = vm.ip if vm else ""
        conns.refresh()
        ctrl.refresh()

    def action_apply_route(self) -> None:
        self.query_one("#controls", ControlsWidget).apply()

    def action_refresh(self) -> None:
        self._refresh_data()

    def action_show_help(self) -> None:
        self.notify(
            "←→ выбор ВМ  Tab выбор маршрута  F5 применить  "
            "R обновить  Q выход",
            title="hvcli — справка",
            timeout=4,
        )

    # ── Смена маршрута ────────────────────────────────────────────────────────

    def on_route_changed(self, message: RouteChanged) -> None:
        ctrl = self.query_one("#controls", ControlsWidget)
        ctrl.set_status(f"⏳ Применяю {message.route} для {message.vm_ip}…")
        ctrl.refresh()

        # Выполняем в фоновом потоке чтобы не блокировать TUI
        def _apply():
            ok = self._collector.apply_route(message.vm_ip, message.route)
            save_policy(self.config, message.vm_ip, message.route)
            if ok:
                self.call_from_thread(ctrl.set_status, f"✔ {message.vm_ip} → {message.route}")
            else:
                self.call_from_thread(ctrl.set_status, f"✗ Ошибка применения маршрута")
            self.call_from_thread(self._refresh_data)

        threading.Thread(target=_apply, daemon=True).start()
