"""Точка входа hvcli."""
from __future__ import annotations

import argparse
import sys
from pathlib import Path


def main() -> None:
    from .config import load, ConfigError

    parser = argparse.ArgumentParser(
        prog="hvcli",
        description="TUI-монитор и контроллер Gateway VM (btop-стиль)",
    )
    parser.add_argument(
        "-c", "--config",
        type=Path,
        default=None,
        help="Путь к конфигу YAML (по умолчанию ~/.config/hvcli/config.yaml)",
    )
    args = parser.parse_args()

    cfg_path = None
    if args.config:
        if not args.config.exists():
            print(f"Файл конфига не найден: {args.config}", file=sys.stderr)
            sys.exit(1)
        cfg_path = args.config

    try:
        config = load(cfg_path)
    except ConfigError as e:
        print(f"\n[hvcli] Ошибка конфигурации:\n  {e}\n", file=sys.stderr)
        print("Создайте конфиг:")
        print(f"  mkdir -p ~/.config/hvcli")
        print(f"  cp config.example.yaml ~/.config/hvcli/config.yaml")
        print(f"  # Отредактируйте gateway.host и укажите ваши интерфейсы\n")
        sys.exit(2)

    from .app import HvcliApp
    app = HvcliApp(config)
    app.run()


if __name__ == "__main__":
    main()
