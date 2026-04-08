"""SSH-клиент для управления Gateway VM через paramiko."""
from __future__ import annotations

import os
from dataclasses import dataclass
from typing import Optional

import paramiko

from .config import GatewayConfig


@dataclass
class CmdResult:
    stdout: str
    stderr: str
    exit_code: int

    @property
    def ok(self) -> bool:
        return self.exit_code == 0


class SSHError(Exception):
    pass


class GatewaySSH:
    """Контекст-менеджер SSH-соединения с Gateway VM."""

    def __init__(self, config: GatewayConfig) -> None:
        self._config = config
        self._client: Optional[paramiko.SSHClient] = None

    def connect(self) -> None:
        key_path = os.path.expanduser(self._config.identity_file)
        client = paramiko.SSHClient()
        client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        try:
            client.connect(
                hostname=self._config.host,
                port=self._config.port,
                username=self._config.user,
                key_filename=key_path,
                timeout=self._config.ssh_timeout,
                banner_timeout=self._config.ssh_timeout,
                auth_timeout=self._config.ssh_timeout,
                look_for_keys=False,
                allow_agent=False,
            )
        except paramiko.AuthenticationException as e:
            raise SSHError(f"Ошибка аутентификации SSH на {self._config.host}: {e}") from e
        except paramiko.SSHException as e:
            raise SSHError(f"SSH ошибка ({self._config.host}): {e}") from e
        except OSError as e:
            raise SSHError(f"Не удалось подключиться к {self._config.host}:{self._config.port}: {e}") from e
        self._client = client

    def disconnect(self) -> None:
        if self._client:
            try:
                self._client.close()
            except Exception:
                pass
            self._client = None

    def __enter__(self) -> "GatewaySSH":
        self.connect()
        return self

    def __exit__(self, *_) -> None:
        self.disconnect()

    @property
    def connected(self) -> bool:
        if self._client is None:
            return False
        transport = self._client.get_transport()
        return transport is not None and transport.is_active()

    def run(self, cmd: str, timeout: Optional[int] = None) -> CmdResult:
        """Выполнить команду на шлюзе. Поднимает SSHError при сбое соединения."""
        if not self.connected:
            raise SSHError("SSH соединение не активно")

        t = timeout or self._config.cmd_timeout
        try:
            _, stdout_ch, stderr_ch = self._client.exec_command(cmd, timeout=t)
            stdout = stdout_ch.read().decode(errors="replace").strip()
            stderr = stderr_ch.read().decode(errors="replace").strip()
            exit_code = stdout_ch.channel.recv_exit_status()
        except paramiko.SSHException as e:
            raise SSHError(f"Ошибка выполнения команды: {e}") from e

        return CmdResult(stdout=stdout, stderr=stderr, exit_code=exit_code)

    def sudo(self, cmd: str, timeout: Optional[int] = None) -> CmdResult:
        """Выполнить команду через sudo."""
        return self.run(f"sudo {cmd}", timeout=timeout)

    def run_batch(self, commands: list[str]) -> dict[str, CmdResult]:
        """Выполнить несколько команд, вернуть словарь {cmd: result}."""
        results = {}
        for cmd in commands:
            try:
                results[cmd] = self.run(cmd)
            except SSHError as e:
                results[cmd] = CmdResult(stdout="", stderr=str(e), exit_code=-1)
        return results


class PersistentSSH:
    """SSH с авто-переподключением при потере соединения."""

    def __init__(self, config: GatewayConfig) -> None:
        self._config = config
        self._ssh = GatewaySSH(config)
        self._last_error: Optional[str] = None

    def run(self, cmd: str, timeout: Optional[int] = None) -> CmdResult:
        if not self._ssh.connected:
            try:
                self._ssh.connect()
                self._last_error = None
            except SSHError as e:
                self._last_error = str(e)
                return CmdResult(stdout="", stderr=str(e), exit_code=-1)
        try:
            result = self._ssh.run(cmd, timeout=timeout)
            self._last_error = None
            return result
        except SSHError:
            self._ssh.disconnect()
            # Одна попытка переподключения
            try:
                self._ssh.connect()
                return self._ssh.run(cmd, timeout=timeout)
            except SSHError as e:
                self._last_error = str(e)
                return CmdResult(stdout="", stderr=str(e), exit_code=-1)

    def sudo(self, cmd: str, timeout: Optional[int] = None) -> CmdResult:
        return self.run(f"sudo {cmd}", timeout=timeout)

    @property
    def last_error(self) -> Optional[str]:
        return self._last_error

    @property
    def connected(self) -> bool:
        return self._ssh.connected

    def close(self) -> None:
        self._ssh.disconnect()
