"""Точка входа hvcli."""
from __future__ import annotations

import sys
from pathlib import Path


def main() -> None:
    from .config import load, ConfigError

    # Позволяем передать путь к конфигу аргументом
    cfg_path = None
    if len(sys.argv) > 1:
        p = Path(sys.argv[1])
        if p.exists():
            cfg_path = p
        else:
            print(f"Файл конфига не найден: {p}", file=sys.stderr)
            sys.exit(1)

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
