# Точечная маршрутизация на OpenWrt + AmneziaWG 2.0

Скрипт автоматически настраивает **selective routing** (только выбранные домены через VPN) на роутере OpenWrt с туннелем **AmneziaWG 2.0**.

Основано на [itdoginfo/domain-routing-openwrt](https://github.com/itdoginfo/domain-routing-openwrt), адаптировано под AWG 2.0 (S3/S4, I1–I5, диапазоны H1–H4).

## Что делает скрипт

- Устанавливает пакеты AmneziaWG ([Slava-Shchipunov/awg-openwrt](https://github.com/Slava-Shchipunov/awg-openwrt))
- Настраивает интерфейс `awg0` (параметры вводятся интерактивно)
- Создаёт таблицу маршрутизации `vpn`, mark `0x1`, firewall zone
- Ставит `dnsmasq-full` и список доменов (`getdomains`)
- Скачивает списки доменов (Россия / Украина) с GitHub
- Запускает `getdomains` после boot (init + hotplug WAN + cron)

## Требования

| Параметр | Значение |
|----------|----------|
| OpenWrt | **23.05**, **24.10** или **25.x** (стабильная прошивка) |
| Интернет на роутере | Доступ к GitHub и репозиторию OpenWrt |
| Конфиг AWG | Готовый конфиг клиента AmneziaWG 2.0 |
| RAM | Желательно ≥64 MB (на 32 MB возможны OOM) |
| Flash | Желательно ≥16 MB свободного overlay |

> На слабых роутерах (например **Xiaomi 4A 100M**) не ставьте DNSCrypt/Stubby через скрипт — лучше настроить Stubby вручную после успешной установки.

## Перед запуском

Подключитесь по SSH к роутеру:

```sh
ssh root@192.168.1.1
```

Проверьте время и сеть (важно для HTTPS и `apk`/`opkg`):

```sh
date
ping -c2 1.1.1.1
ntpd -q -p ptbtime1.ptb.de
```

Подготовьте конфиг AmneziaWG — понадобятся значения из `[Interface]` и `[Peer]`:

- `PrivateKey`, `Address`
- `Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `S3`, `S4`
- `H1`–`H4` (число или диапазон, напр. `123456-123500`)
- `I1`–`I5` (опционально, напр. `<r 128>`)
- `PublicKey`, `PresharedKey`, `Endpoint`

## Запуск (правильный способ)

### Вариант 1 — скачать и запустить (рекомендуется)

```sh
wget -O /tmp/getdomains-install.sh \
  https://raw.githubusercontent.com/maratatom/getdomen/main/getdomains-install.sh

chmod +x /tmp/getdomains-install.sh
sh /tmp/getdomains-install.sh
```

### Вариант 2 — одной строкой

```sh
wget -O - https://raw.githubusercontent.com/maratatom/getdomen/main/getdomains-install.sh | sh
```

### Что НЕ использовать

```sh
# НЕПРАВИЛЬНО — HTML-страница GitHub, не скрипт:
wget ... https://github.com/maratatom/getdomen/blob/main/getdomains-install.sh

# НЕПРАВИЛЬНО — на OpenWrt часто не работает (BusyBox ash):
sh <(wget -O - https://raw.githubusercontent.com/...)
```

## Интерактивные шаги

### 1. Туннель

```
1) AmneziaWG 2.0              — основной VPN для точечной маршрутизации
2) AmneziaWG 2.0 For YouTube  — отдельный туннель awg1 только для YouTube
3) Skip                       — пропустить настройку AWG
```

Для обычной схемы выбирайте **1**.

### 2. Параметры AmneziaWG

Скрипт запросит все ключи и параметры обфускации из конфига AWG 2.0.

### 3. DNS resolver

```
1) No [Default]   — рекомендуется на слабых роутерах
2) DNSCrypt2
3) Stubby
```

На flash <32 MB скрипт автоматически пропускает этот шаг.

### 4. Список доменов

```
1) Russia inside
2) Russia outside
3) Ukraine
4) Skip
```

После установки SSH может оборваться — это нормально (`network restart`). Переподключитесь через ~30 секунд.

## Проверка после установки

```sh
ifstatus awg0
awg show
ip rule show | grep vpn
ip route show table vpn
ls -la /tmp/dnsmasq.d/domains.lst
logread | grep getdomains
```

Ожидаемый результат:

- `awg0` — `up: true`
- `latest handshake` — несколько секунд/минут назад
- `ip rule` — `fwmark 0x1 lookup vpn`
- `domains.lst` — файл ~50 KB

## getdomains после перезагрузки

Список доменов хранится в `/tmp` и **сбрасывается при reboot**. Скрипт создаёт три механизма автозапуска:

1. `/etc/init.d/getdomains` (START=99, ждёт сеть и DNS)
2. `/etc/hotplug.d/iface/99-getdomains` (после `wan ifup`)
3. cron: `@reboot sleep 90` + каждые 8 часов

Ручной запуск при необходимости:

```sh
/etc/init.d/getdomains start
```

## Stubby (опционально, вручную)

Если нужен DoT и скрипт его не ставил:

```sh
apk update && apk add stubby

uci set dhcp.@dnsmasq[0].noresolv='1'
uci -q delete dhcp.@dnsmasq[0].server
uci add_list dhcp.@dnsmasq[0].server='127.0.0.1#5453'
uci add_list dhcp.@dnsmasq[0].server='/use-application-dns.net/'
uci commit dhcp

/etc/init.d/stubby enable
/etc/init.d/stubby start
/etc/init.d/dnsmasq restart
```

## Устранение проблем

| Проблема | Решение |
|----------|---------|
| `syntax error: unexpected newline` | Используйте **raw** URL, не `/blob/` |
| `apk failed` / `opkg failed` | `ntpd -q -p ptbtime1.ptb.de`, затем `apk update` |
| `dnsmasq-full` → **Killed** | Мало RAM; перезагрузка, `sync; echo 3 > /proc/sys/vm/drop_caches`, повтор |
| После reboot нет маршрутизации | `logread \| grep getdomains`, затем `/etc/init.d/getdomains start` |
| Роутер пропал после установки | Сброс кнопкой; на слабом железе не ставить лишние пакеты |
| `sh <(...)` не работает | Используйте `wget -O /tmp/... && sh /tmp/...` |

## Обновление скрипта

```sh
wget -O /tmp/getdomains-install.sh \
  https://raw.githubusercontent.com/maratatom/getdomen/main/getdomains-install.sh
sh /tmp/getdomains-install.sh
```

> Повторный запуск может дублировать часть UCI-настроек. На чистой прошивке запускайте один раз.

## Ссылки

- Репозиторий: https://github.com/maratatom/getdomen
- Пакеты AWG: https://github.com/Slava-Shchipunov/awg-openwrt
- Списки доменов: https://github.com/itdoginfo/allow-domains
- Оригинальная схема: https://itdog.info/tochechnaya-marshrutizaciya-na-routere-s-openwrt-wireguard-i-dnscrypt/

## Лицензия

Скрипт основан на открытых решениях сообщества OpenWrt / itdog.info. Используйте на свой риск — откат только вручную или сбросом роутера.
