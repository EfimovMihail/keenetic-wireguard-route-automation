# Keenetic WireGuard Route Automation

Bash-скрипт для автоматизации настройки AmneziaWG/WireGuard ASC-параметров и статических маршрутов на роутерах Keenetic через SSH.

## Что делает скрипт

- Находит реальный WireGuard-интерфейс по имени VPN-профиля в Keenetic.
- Извлекает Keenetic ASC-команду из `.conf` файла.
- Заменяет стандартный `Wireguard0` из конфига на реальный `WireguardX`, созданный роутером.
- Конвертирует маршруты из Windows `.bat` файла в команды Keenetic CLI формата `ip route`.
- Применяет команды через SSH с помощью `expect`.
- Сохраняет конфигурацию роутера.

## Требования

- Linux
- expect
- Включённый SSH-доступ к роутеру Keenetic

Установка зависимостей:

sudo apt update
sudo apt install expect


Использование:

./scripts/keenetic_apply.sh PL ./examples/example.conf ./examples/example-routes.bat

Если имя профиля содержит пробелы или скобки:

./scripts/keenetic_apply.sh "NL (2)" ./examples/example.conf ./examples/example-routes.bat


Описание:

1. Импортировать .conf файл вручную через веб-интерфейс Keenetic.
2. Задать VPN-подключению понятное имя, например PL.
3. Запустить скрипт, передав имя профиля, .conf файл и .bat файл с маршрутами.
4. Проверить сгенерированные команды.
5. Ввести YES, чтобы применить команды на роутере.

