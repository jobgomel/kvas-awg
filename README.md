# Kvas-AmneziaWG (kvas-awg) 🛡️

Модульное расширение для менеджера маршрутизации **Kvas** ([qzeleza/kvas](https://github.com/qzeleza/kvas)), добавляющее поддержку протокола **AmneziaWG 3.1** (а также 1.0, 2.0 и 3.0)
на роутерах Keenetic с развернутой средой Entware.

Построено по модульной архитектуре аналогично пакету **kvas-hysteria** ([jobgomel/kvas-hysteria](https://github.com/jobgomel/kvas-hysteria)),
но использует полностью userspace-движок `wireproxy-awg` ([artem-russkikh/wireproxy-awg](https://github.com/artem-russkikh/wireproxy-awg)).
Не требует компиляции или загрузки сторонних модулей ядра (`kmod-amneziawg`), работает стабильно на любых ревизиях ядра KeeneticOS
и не затрагивает встроенный в прошивку стек WireGuard.

---

## ✨ Возможности и особенности

* **Поддержка AmneziaWG 3.1:** Все актуальные параметры обфускации и защиты от DPI:
  * `HeaderProtectionKey`
  * `ContentPaddingAddition`
  * `RandomTrailers`, `DisableCookies`
  * Диапазоны заголовков `H1`–`H4` и таймингов (`RekeyAfterTime`, `PersistentKeepalive` и др.)
  * Базовые параметры AWG 1.0/2.0 (`Jc`, `Jmin`, `Jmax`, `S1`, `S2`)
* **Автоматический парсер ссылок:** Поддерживает форматы:
  * `vpn://W0ludGVyZmF...` (Base64-представление .conf файла)
  * `awg://W0ludGVyZmF...` / `amnezia://...`
  * Прямая Base64-строка
  * Локальный файл `.conf` (`kvas-awg add /opt/etc/awg/client.conf`)
  * Прямая ссылка HTTP/HTTPS на конфигурационный файл
* **Бесшовная интеграция с KeeneticOS и Kvas:** 
  * Автоматически регистрирует прокси-интерфейс `Proxy42` (`Kvas-proxy-awg`) через RCI API (`localhost:79/rci/`).
  * Для переключения трафика достаточно выполнить `kvas vpn set`.
* **Совместимость с Hysteria 2:** 
  * Использует порты `10818` (SOCKS5) ~~и `10819` (HTTP)~~, имя интерфейса `Proxy42`. Пакеты `kvas-hysteria` (порт 10808, `Proxy41`) и `kvas-awg` могут быть установлены параллельно на одном роутере без взаимных конфликтов.
* **Режим совместимости с WireGuard NDMS 5.2:**
  * Позволяет использовать штатное WireGuard/AmneziaWG-подключение NDMS (`nwgN`) как источник туннеля для SOCKS5 на порту `10818`.
  * Публикует SOCKS5 через отдельный процесс `xray` с конфигом `/opt/etc/awg/proxy.json`; `Proxy42` продолжает работать без изменений.
  * Для доступа к прокси из LAN задайте `XRAY_LISTEN_IP="0.0.0.0"` в `env.sh` (по умолчанию `127.0.0.1`).
  * При нехватке места на `/opt` (меньше `COMPAT_KEEP_SPACE_MB`, по умолчанию 100 MB) бинарник `wireproxy` удаляется и восстанавливается при возврате в режим `0`.
* **Автоопределение архитектуры процессора:** Автоматически скачивает и верифицирует нужный бинарник `wireproxy-awg` под платформы Keenetic:
  * `mipsle` (MediaTek MT7621AT, MT7628, EN7512, EN7516 — большинство роутеров Keenetic)
  * `arm` (ARMv7 32-bit: Cortex-A7 / Cortex-A9, например Ultra KN-1810, Giga KN-1010)
  * `arm64` (AArch64: Cortex-A53, например Ultra KN-1811, Titan KN-1812, Peak KN-2710)
  * `amd64` / `386` (для x86/x64 платформ)

---

## 🛠 Установка

### Вариант 1. Через curl (из репозитория GitHub)
```bash
# Установка последней стабильной версии (latest)
curl -sL https://raw.githubusercontent.com/jobgomel/kvas-awg/main/install.sh | sh

# Или установка определенной версии (например, 1.2.0)
curl -sL https://raw.githubusercontent.com/jobgomel/kvas-awg/main/install.sh | sh -s -- 1.2.0

# Просмотр доступных версий релиза
curl -sL https://raw.githubusercontent.com/jobgomel/kvas-awg/main/install.sh | sh -s -- list
```


### Вариант 2. Из архива (офлайн / распаковка на роутере)
1. Распакуйте архив в любую временную папку на роутере:
   ```bash
   tar -xzf kvas-awg-1.0.0.tar.gz
   cd kvas-awg-1.0.0
   chmod +x install.sh
   ./install.sh
   ```
2. Скрипт создаст структуру папок в `/opt/apps/kvas-awg`, настроит системный симлинк `/opt/bin/kvas-awg` и скачает бинарник `wireproxy-awg`.

---

## 🚀 Использование и управление

Управление осуществляется через CLI утилиту `kvas-awg`.

### 1. Добавление конфигурации
Передайте ссылку или файл команде `add`:
```bash
# Импорт ссылки vpn:// (кавычки обязательны!)
kvas-awg add "vpn://W0ludGVyZmFjZV0KUHJpdmF0ZUtleSA9..."

# Или импорт файла конфигурации:
kvas-awg add /opt/etc/awg/client.conf
```
Скрипт автоматически:
1. Распарсит параметры AmneziaWG 3.1.
2. Сконфигурирует локальный SOCKS5 на `127.0.0.1:10818`.
3. Сохранит конфигурацию в `/opt/etc/awg/awg.conf`.
4. Зарегистрирует интерфейс `Proxy42 (Kvas-proxy-awg)` в KeeneticOS.
5. Перезапустит службу и проведет экспресс-тест соединения.

### 2. Подключение к Kvas
После добавления туннеля переключите Kvas на новый интерфейс:
```bash
kvas vpn set
```
В интерактивном меню выберите интерфейс **Proxy42 (Kvas-proxy-awg)**.

### 3. Экспресс-тест
Проверка доступности интернета и внешнего IP-адреса через туннель:
```bash
kvas-awg test
```

### 4. Управление службой и обновление
```bash
kvas-awg -v | --version       # Вывод текущей версии пакета kvas-awg и wireproxy
kvas-awg update               # Обновление пакета kvas-awg до последней стабильной версии
kvas-awg update list          # Просмотр доступных версий (тегов) на GitHub
kvas-awg update 1.2.0         # Установка конкретной версии (или ветки: kvas-awg update main)
kvas-awg install              # Скачать/обновить бинарный файл wireproxy-awg
kvas-awg start                # Запуск туннеля
kvas-awg stop                 # Остановка
kvas-awg restart              # Перезапуск
kvas-awg status               # Текущее состояние процесса (PID, число потоков, RSS) и Endpoint
kvas-awg log                  # Просмотр последних строк журнала работы
```

### 5. Профили ресурсов (ОЗУ и CPU)
Для оптимизации потребления ресурсов в пакет встроены 3 готовых профиля производительности и система автокалибровки:
```bash
kvas-awg mode                 # Просмотр текущего профиля и параметров роутера
kvas-awg mode eco             # 1 поток, 16MiB RAM, GOGC=20 (Skipper 4G, роутеры 128-256MB)
kvas-awg mode balanced        # 2 потока, 24MiB RAM, GOGC=25 (Оптимальный баланс по умолчанию)
kvas-awg mode perf            # 3 потока, 48MiB RAM, GOGC=65 (Ultra ARM, Titan, 512MB-1GB RAM)
kvas-awg mode auto            # Автоподбор профиля под объем ОЗУ и процессор
```

* **Автокалибровка:** При первичной установке пакета скрипт автоматически определит объем ОЗУ и процессор, выставив подходящий режим (например, `eco` для Skipper 4G 256MB, `perf` для Ultra ARM 1GB, `balanced` для Ultra MIPS 512MB).
* **Мгновенное применение:** При переключении профиля служба `wireproxy` автоматически перезапустится с новыми лимитами Go Runtime (`GOMAXPROCS`, `GOMEMLIMIT`, `GOGC`, `GODEBUG`).
* **Ручная правка:** Продвинутые пользователи могут задавать любые кастомные значения в файле `/opt/apps/kvas-awg/etc/conf/env.sh` (в статусе отобразится профиль `custom`).

### 6. Режим совместимости с WireGuard NDMS (`kvas-awg vpn`)
Если в NDMS 5.2 уже настроено WireGuard/AmneziaWG-подключение (например, `nwg1`), пакет может использовать его вместо `wireproxy`:
```bash
kvas-awg vpn                # Показать текущий режим: 0:wireproxy или N:nwgN
kvas-awg vpn set            # Интерактивный выбор режима (сканирует WireGuard NDMS)
kvas-awg vpn set 0          # Переключиться на wireproxy (awg.conf)
kvas-awg vpn set 1          # Переключиться на Wireguard1/nwg1 без интерактива
```

* Меню оформлено в стиле `kvas vpn set`: номер, имя подключения, IPv4 и статус `В СЕТИ`/`ОТКЛЮЧЕН`; текущий режим помечается как `текущий`.
* Серверные подключения (`server-owned`) отображаются, но недоступны для выбора.
* Для режима NDMS требуется установленный пакет `xray` (`/opt/sbin/xray`).
* MTU `Proxy42` синхронизируется с MTU выбранного `nwgN`.
* Лог xray в режиме NDMS: `/tmp/kvas-awg-xray.log`, размер ограничивается автоматически (watchdog).
* `kvas-awg add` в режиме NDMS обновляет `/opt/etc/awg/awg.conf` без перезапуска xray.

Настройки в `/opt/apps/kvas-awg/etc/conf/env.sh`:
```sh
XRAY_LISTEN_IP="127.0.0.1"     # 0.0.0.0 — доступ к SOCKS5 из LAN
VPN_MODE="0"                   # текущий режим (0 = wireproxy, N = nwgN)
COMPAT_KEEP_SPACE_MB=100       # порог удаления wireproxy при нехватке места
```

### 7. Удаление пакета
Для полного удаления службы, бинарников и созданного прокси-интерфейса из KeeneticOS:
```bash
kvas-awg uninstall
```

---

## 📁 Структура каталогов

```text
/opt/apps/kvas-awg/
├── bin/
│   ├── manager.sh              # Главный CLI-инструмент управления
│   ├── vpn_lib.sh              # Функции режима совместимости NDMS (сканер, конфиг xray, MTU)
│   └── wireproxy               # Userspace Go-бинарник wireproxy-awg
└── etc/
    ├── conf/
    │   └── env.sh              # Переменные среды, порты и имена интерфейсов
    ├── init.d/
    │   └── S99awg              # Служба автозапуска Entware и запуск watchdog
    └── ndm/
        ├── check_space.sh      # Проверка свободного места во flash/USB
        ├── test_connection.sh  # Скрипт экспресс-тестирования проксирования
        └── watchdog.sh         # Интеллектуальный сторожевой мониторинг туннеля

/opt/etc/awg/
└── awg.conf                    # Рабочая конфигурация AmneziaWG 3.1
```
