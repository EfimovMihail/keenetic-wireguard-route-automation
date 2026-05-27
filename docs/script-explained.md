#!/usr/bin/env bash

# Строгий режим bash:
# -e: остановить скрипт при ошибке команды
# -u: ошибка, если используется несуществующая переменная
# pipefail: если ошибка внутри pipe, весь pipe считается ошибочным
set -euo pipefail

# Первый аргумент — имя VPN-подключения в Keenetic.
# Это то, что в show interface отображается как description.
# Например: PL, NL, "NL (2)"
PROFILE_NAME="${1:-}"

# Второй аргумент — путь к .conf файлу AmneziaWG/WireGuard.
# Из него берём строку "# Keenetic: interface Wireguard0 wireguard asc ..."
CONF_FILE="${2:-}"

# Третий аргумент — путь к .bat файлу с маршрутами.
# Например файл, где много строк route ADD ... MASK ...обычно маршрутов много, а 
BAT_FILE="${3:-}"

# IP роутера Keenetic (по умолчанию мой, меняем по желанию)
ROUTER="192.168.1.1"

# Пользователь для входа в Keenetic по SSH (по умолчанию мой, меняем по желанию)
USER="admin"

# Проверяем, что пользователь передал все 3 аргумента
if [ -z "$PROFILE_NAME" ] || [ -z "$CONF_FILE" ] || [ -z "$BAT_FILE" ]; then
  echo "Usage:"
  echo "  $0 <profile_name> <config.conf> <routes.bat>"
  echo
  echo "Examples:"
  echo "  $0 PL ./PL.conf ./routes.bat"
  echo "  $0 \"NL (2)\" ./NL.conf ./routes.bat"
  exit 1
fi

# Проверяем, что .conf файл существует
if [ ! -f "$CONF_FILE" ]; then
  echo "ERROR: Config file not found: $CONF_FILE"
  exit 1
fi

# Проверяем, что .bat файл существует
if [ ! -f "$BAT_FILE" ]; then
  echo "ERROR: Routes file not found: $BAT_FILE"
  exit 1
fi

# Спрашиваем пароль от роутера.
# -rsp ввод будет без лишниз обработок, "скрытый(хотя это временная заглушка и небезопасно)" и приглашение
read -rsp "Keenetic password: " PASSWORD
echo

# Создаём временную папку.
# Туда положим вывод show interface и сгенерированные команды.
WORKDIR="$(mktemp -d)"

# Файл, куда сохраним вывод команды show interface (команда из веб-морды)
SHOW_INTERFACE_FILE="$WORKDIR/show-interface.txt"

# Файл, куда сохраним команды, которые потом отправим в роутер
COMMANDS_FILE="$WORKDIR/commands-to-apply.txt"

# Передаём параметры в expect через переменные окружения.
# Так удобнее, чем подставлять их прямо внутрь expect-блока.
export KEENETIC_ROUTER="$ROUTER"
export KEENETIC_USER="$USER"
export KEENETIC_PASSWORD="$PASSWORD"

echo "[1/6] Reading Keenetic interfaces..."

# Подключаемся к Keenetic по SSH и выполняем show interface.
#
# expect нужен потому, что CLI Keenetic интерактивный:
# сначала надо дождаться password,
# потом дождаться приглашения (config)> ,
# потом отправить команду.
# иначе шайтан-машина работать нормально не будет
expect > "$SHOW_INTERFACE_FILE" <<'EXPECT_EOF'
set timeout 60

spawn ssh $env(KEENETIC_USER)@$env(KEENETIC_ROUTER)

expect {
    "password:" {
        send "$env(KEENETIC_PASSWORD)\r"
    }
    "(config)>" {
    }
}

expect "(config)>"
send "show interface\r"

expect "(config)>"
send "exit\r"

expect eof
EXPECT_EOF

# тут мы запускает expect и весь её вывод сохраним в файл $SHOW_INTERFACE_FILE,
# и всё, что ниже до EXPECT_EOF, передадим как сценарий для expect, скрипт внутри скрипта.
# по сути получится стандартный ssh admin@192.168.1.1

echo "[2/6] Searching WireGuard interface by profile name: $PROFILE_NAME"

# Теперь парсим show interface.
#
# Нам нужно найти блок, где:
#   description: PL 
# или что мы там кидали в веб морду
# там будет название файла, которое добавили
#
# И получить из этого же блока:
#   interface-name: Wireguard1
# или другой WireguardXXX 
# он их создает поочерёдно обычно
#
# То есть скрипт делает связку:
#   PL -> Wireguard1
#
# У Keenetic вывод может быть в разных форматах:
#
# Вариант 1:
#   interface-name: Wireguard1
#   description: PL
#
# Вариант 2:
#   "interface-name": "Wireguard1",
#   "description": "PL",
#
# Поэтому awk учитывает оба варианта.
# Кусок с очисткой строки помогал делать коллега
IFACE="$(awk -v profile="$PROFILE_NAME" '
  # Функция очистки строки:
  # убирает \r, пробелы, кавычки и запятые
  function clean(s) {
    gsub(/\r/, "", s)
    gsub(/^[[:space:]]+/, "", s)
    gsub(/[[:space:]]+$/, "", s)
    gsub(/^"/, "", s)
    gsub(/",?$/, "", s)
    return s
  }

  # Формат:
  # Interface, name = "Wireguard1"
  /^Interface, name =/ {
    line=$0
    sub(/^Interface, name = "/, "", line)
    sub(/"$/, "", line)
    iface=clean(line)
  }

  # Формат:
  # interface-name: Wireguard1
  /^[[:space:]]*interface-name:/ {
    iface=clean($2)
  }

  # Формат:
  # "interface-name": "Wireguard1",
  /^[[:space:]]*"interface-name":/ {
    line=$0
    sub(/^[[:space:]]*"interface-name":[[:space:]]*/, "", line)
    iface=clean(line)
  }

  # Формат:
  # description: PL
  /^[[:space:]]*description:/ {
    line=$0
    sub(/^[[:space:]]*description:[[:space:]]*/, "", line)
    desc=clean(line)

    # Если description совпал с тем, что передали в скрипт,
    # и найденный интерфейс похож на Wireguard0/Wireguard1/etc,
    # то печатаем его и выходим.
    if (desc == profile && iface ~ /^Wireguard[0-9]+$/) {
      print iface
      exit
    }
  }

  # Формат:
  # "description": "PL",
  /^[[:space:]]*"description":/ {
    line=$0
    sub(/^[[:space:]]*"description":[[:space:]]*/, "", line)
    desc=clean(line)

    if (desc == profile && iface ~ /^Wireguard[0-9]+$/) {
      print iface
      exit
    }
  }
' "$SHOW_INTERFACE_FILE")"

# Если интерфейс не нашли — показываем отладку
if [ -z "$IFACE" ]; then
  echo "ERROR: Could not find WireGuard interface with description: $PROFILE_NAME"
  echo
  echo "Debug: descriptions found:"
  grep -i "description" "$SHOW_INTERFACE_FILE" || true
  echo
  echo "Temporary file with show interface output:"
  echo "$SHOW_INTERFACE_FILE"
  exit 1
fi

echo "Found interface: $IFACE"

echo "[3/6] Extracting Keenetic ASC command from .conf..."

# В .conf ищем строку:
# # Keenetic: interface Wireguard0 wireguard asc ...
#
# В конфигах обычно эта строка уже готовая.
# Нам не надо вручную вытаскивать Jc/Jmin/Jmax/S1/S2/H1/H2/H3/H4.
ASC_COMMAND="$(grep -i '^# Keenetic:' "$CONF_FILE" | head -n 1 | sed 's/^# Keenetic:[[:space:]]*//')"

# Если строки "# Keenetic:" нет — дальше идти нельзя
if [ -z "$ASC_COMMAND" ]; then
  echo "ERROR: Could not find '# Keenetic:' line in config file"
  exit 1
fi

# В .conf обычно написано:
# interface Wireguard0 wireguard asc ...
#
# Но после импорта Keenetic мог создать Wireguard1/Wireguard2/etc
# Поэтому заменяем Wireguard0 из файла на реальный интерфейс,
# который нашли по description.
ASC_COMMAND_FIXED="$(echo "$ASC_COMMAND" | sed -E "s/^interface[[:space:]]+Wireguard[0-9]+/interface $IFACE/")"

echo "ASC command:"
echo "$ASC_COMMAND_FIXED"

echo "[4/6] Generating route commands from .bat..."

# Считаем количество маршрутов в .bat.
#
# Ожидаемый формат строки:
# route ADD 8.34.0.0 MASK 255.255.0.0 0.0.0.0
# это поле инормационное, т.к по началу маршрутов для 
# теста было мало. решил не убирать
ROUTE_COUNT="$(
  awk '
    BEGIN { IGNORECASE=1; count=0 }

    $1 == "route" && toupper($2) == "ADD" && toupper($4) == "MASK" {
      count++
    }

    END { print count }
  ' "$BAT_FILE"
)"

# Генерируем файл команд для Keenetic.
#
# В файл попадёт:
# 1. ASC-команда
# 2. Маршруты
# 3. system configuration save
# 4. exit
{
  # Сначала добавляем ASC-команду
  echo "$ASC_COMMAND_FIXED"

  # Конвертируем Windows route ADD в Keenetic ip route.
  #
  # Было в .bat:
  # route ADD 8.34.0.0 MASK 255.255.0.0 0.0.0.0
  #
  # Станет для Keenetic:
  # ip route 8.34.0.0 255.255.0.0 Wireguard1 auto
  awk -v iface="$IFACE" '
    BEGIN { IGNORECASE=1 }

    $1 == "route" && toupper($2) == "ADD" && toupper($4) == "MASK" {
      print "ip route " $3 " " $5 " " iface " auto"
    }
  ' "$BAT_FILE" | sort -u

  # Сохраняем конфигурацию роутера
  echo "system configuration save"

  # Выходим из CLI
  echo "exit"
} > "$COMMANDS_FILE"

echo
echo "Generated commands:"
echo "-------------------"
cat "$COMMANDS_FILE"
echo "-------------------"
echo
echo "Routes found: $ROUTE_COUNT"
echo
echo "Generated commands file:"
echo "$COMMANDS_FILE"
echo

# Защита от случайного применения
# Больше нужна была как стоп при отладке код выше
# Скрипт сначала показывает команды.
# Пока не введём YES — в роутер ничего не отправит.
read -rp "Apply these commands to Keenetic? Type YES: " CONFIRM

if [ "$CONFIRM" != "YES" ]; then
  echo "Cancelled."
  echo "Generated commands are here:"
  echo "$COMMANDS_FILE"
  exit 0
fi

echo "[5/6] Applying commands to Keenetic..."

# Передаём путь к файлу команд в expect
export KEENETIC_COMMANDS_FILE="$COMMANDS_FILE"

# Подключаемся к Keenetic и отправляем команды по одной.
#
# Важно:
# expect ждёт prompt "(config)>" перед каждой следующей командой.
# Это стабильнее, чем просто:
# ssh admin@192.168.1.1 < commands.txt
#
# Потому что Keenetic CLI интерактивный и может не успевать принимать
# огромную пачку команд без ожидания.
expect <<'EXPECT_EOF'
set timeout 300

spawn ssh $env(KEENETIC_USER)@$env(KEENETIC_ROUTER)

expect {
    "password:" {
        send "$env(KEENETIC_PASSWORD)\r"
    }
    "(config)>" {
    }
}

set fp [open "$env(KEENETIC_COMMANDS_FILE)" r]

while {[gets $fp line] >= 0} {
    if {$line eq ""} {
        continue
    }

    expect "(config)>"
    send "$line\r"
}

close $fp

expect eof
EXPECT_EOF

echo "[6/6] Done."
echo "Generated commands were saved here:"
echo "$COMMANDS_FILE"