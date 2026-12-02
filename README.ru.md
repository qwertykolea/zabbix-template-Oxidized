# Шаблон Zabbix и интеграция для Oxidized

**Язык:** [English](README.md) | **Русский**

Интеграция мониторинга **Oxidized** (нативная установка с `systemd` на Ubuntu / Debian) через **Zabbix Agent 2 (Passive)**, совместимая с **Zabbix 7.0, 7.4, 8.0 и 8.2** (схема проверена по официальной документации Zabbix 7.0–8.2; проверено вживую на Debian + Oxidized 0.38.0 + Zabbix Agent 2).

## Архитектура

Интеграция работает без необходимости включать `oxidized-web` или открывать входящие порты Zabbix Trapper (`10051`):

1. **Oxidized `exec` hook** (`scripts/oxidized-zabbix-hook` -> `/usr/local/bin/oxidized-zabbix-hook`) вызывается на события `node_success`, `node_fail`, `post_store`, `nodes_done` и атомарно сохраняет состояние каждого устройства и статистику циклов в `/var/lib/oxidized-zabbix/`.
2. **Коллектор для Zabbix Agent 2** (`scripts/oxidized-zabbix-collector` -> `/usr/local/bin/oxidized-zabbix-collector`) вызывается через `UserParameter=oxidized.status`, `UserParameter=oxidized.version` и `UserParameter=oxidized.web.version`, возвращая компактный JSON и установленные версии Oxidized / `oxidized-web`.
3. **Универсальный шаблон Zabbix** ([`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml), схема экспорта `7.0` — поддерживается напрямую в Zabbix 7.0 и автоматически конвертируется при импорте в 7.4, 8.0 и 8.2) опрашивает `oxidized.status` (`history: 0`), вычисляет возраст бэкапов на хосте Oxidized (не зависит от рассинхрона часов), отслеживает `systemd.unit.info` (статус и рестарты), использует LLD с `DISABLE_AFTER` (`1d`) и включает 2-страничный дашборд **Oxidized Overview**.

## Требования

- Ubuntu / Debian с `systemd`
- **Python >= 3.8** (`python3`)
- **Zabbix Agent 2** (`zabbix-agent2`, пользователь `zabbix`)
- Опционально: `ruby` (используется в `install.sh` для проверки синтаксиса YAML конфига Oxidized)

## Отслеживаемые события и приоритеты триггеров

| Триггер | Приоритет | Условие |
| --- | --- | --- |
| `Oxidized: Service {$OXIDIZED.SERVICE.NAME} is not active` | **High** | `systemd`-юнит Oxidized не в состоянии `active` |
| `Oxidized: Service status data is missing` | **High** | `nodata()` по `systemd.unit.info` дольше `{$OXIDIZED.COLLECTOR.NODATA}` (по умолчанию `5m`) |
| `Oxidized: Collector data is missing` | **High** | `nodata()` по `oxidized.collector.ts` дольше `{$OXIDIZED.COLLECTOR.NODATA}` (обнаруживает отказ коллектора/прав) |
| `Oxidized: All devices failed backup` | **High** | Все отслеживаемые устройства завершились с ошибкой в последнем цикле |
| `Oxidized: Backup cycle stalled` | **High** | `last_cycle_age > {$OXIDIZED.CYCLE.MAX_AGE}` (по умолчанию `7200` с) |
| `Oxidized [{#OX.NODE}]: Backup failed` | **Average** | Ошибка бэкапа (`fail`, `no_connection`, `timelimit`) за `{$OXIDIZED.FAIL.CONSECUTIVE:"{#OX.GROUP}"}` попыток; в имени события выводятся IP и санитайзенный `OX_ERR_REASON` |
| `Oxidized: Corrupt state files detected` | **Warning** | Один или несколько повреждённых state-файлов пропущены коллектором (`corrupt_files > 0`) |
| `Oxidized: Service is restarting frequently` | **Warning** | Счётчик `NRestarts` вырос на `{$OXIDIZED.SERVICE.MAX_RESTARTS}` (по умолчанию `3`) за 15 минут |
| `Oxidized: No backup cycle has completed yet` | **Warning** | Мониторинг работает дольше `{$OXIDIZED.CYCLE.MAX_AGE}`, но ни один цикл `nodes_done` ещё не завершился |
| `Oxidized [{#OX.NODE}]: Backup is outdated` | **Warning** | `last_success_age > {$OXIDIZED.BACKUP.MAX_AGE:"{#OX.GROUP}"}` (по умолчанию `86400` с). Зависит от статуса сервиса и `Backup failed` |
| `Oxidized [{#OX.NODE}]: Never backed up successfully` | **Warning** | Устройство ни разу не было успешно забэкаплено с начала мониторинга |
| `Oxidized [{#OX.NODE}]: Configuration changed` | **Info** | `change(last_change) > 0`; авто-закрытие при `last_change_age > 180` |
| `Oxidized [{#OX.NODE}]: Slow backup fetch` | **Info** | Два последних задания (`DISCARD_UNCHANGED` по заданиям) длились дольше `{$OXIDIZED.JOB.MAX_TIME:"{#OX.GROUP}"}` (по умолчанию `180` с) |

## Установка

### 1. Установка на сервер Oxidized (Ubuntu / Debian)

**Быстрая установка одной командой (без скачивания git-репозитория):**

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash
```

> **Примечание:** При запуске через pipe (`curl | sudo bash`) установщик работает без подтверждения и автоматически перезапускает `zabbix-agent2` и `oxidized`. Чтобы зафиксировать конкретный релиз, передайте `-s -- --ref v1.0.0`, либо клонируйте репозиторий и проверьте скрипты перед запуском:

```bash
git clone https://github.com/qwertykolea/zabbix-template-Oxidized.git
cd zabbix-template-Oxidized
sudo ./install.sh
```

Флаги установщика:
- `--oxidized-config PATH` — явный путь к `config` Oxidized
- `--oxidized-user USER` — явный пользователь, от которого запущен Oxidized
- `--service NAME` — имя `systemd`-сервиса (по умолчанию определяется автоматически)
- `--state-dir PATH` — каталог хранения состояния (по умолчанию `/var/lib/oxidized-zabbix`)
- `--ref REF` — ветка или тег для скачивания в standalone-режиме (по умолчанию `main`)
- `--no-restart` — не перезапускать сервисы после установки (полезно во время цикла бэкапа)
- `--yes`, `-y` — неинтерактивный режим при локальном запуске `./install.sh`

### 2. Импорт шаблона на сервер Zabbix (7.0 / 7.4 / 8.0 / 8.2)

1. В веб-интерфейсе Zabbix откройте **Data collection -> Templates -> Import**.
2. Выберите файл [`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml) и нажмите **Import**.
3. Откройте Linux-хост сервера Oxidized (**Data collection -> Hosts**) и привяжите **`Oxidized by Zabbix agent 2`**.

## Макросы шаблона

- `{$OXIDIZED.SERVICE.NAME}` — имя `systemd`-юнита (по умолчанию `oxidized.service`)
- `{$OXIDIZED.SERVICE.MAX_RESTARTS}` — порог рестартов сервиса за 15 минут (по умолчанию `3`)
- `{$OXIDIZED.COLLECTOR.NODATA}` — время без данных от коллектора/systemd до алерта (по умолчанию `5m`)
- `{$OXIDIZED.CYCLE.MAX_AGE}` — максимальный возраст `nodes_done` в секундах (по умолчанию `7200`)
- `{$OXIDIZED.BACKUP.MAX_AGE}` — максимальный возраст последнего успешного бэкапа в секундах (по умолчанию `86400`; поддерживает контекст группы `{$OXIDIZED.BACKUP.MAX_AGE:"{#OX.GROUP}"}`)
- `{$OXIDIZED.FAIL.CONSECUTIVE}` — число подряд идущих ошибок до алерта (по умолчанию `1`; поддерживает контекст группы)
- `{$OXIDIZED.JOB.MAX_TIME}` — порог длительности опроса узла в секундах (по умолчанию `180`; поддерживает контекст группы)
- `{$OXIDIZED.LLD.DISABLE_AFTER}` — через сколько отключать пропавшие устройства LLD (по умолчанию `1d`)
- `{$OXIDIZED.LLD.LIFETIME}` — через сколько удалять пропавшие устройства LLD (по умолчанию `7d`)
- `{$OXIDIZED.NODE.NAME.MATCHES}` / `{$OXIDIZED.NODE.NAME.NOT_MATCHES}` — regex-фильтры имён устройств
- `{$OXIDIZED.NODE.GROUP.MATCHES}` / `{$OXIDIZED.NODE.GROUP.NOT_MATCHES}` — regex-фильтры групп устройств

## Масштабирование и ограничения

- Размер JSON-пейлоада составляет примерно **~350–400 байт на устройство** (~150 КБ при 400 устройствах).
- При **>300 устройствах** задайте `Timeout=10` (или выше) в `/etc/zabbix/zabbix_agent2.conf`.
- При использовании **Zabbix Proxy** учитывайте, что текстовые значения >64 КБ могут обрезаться прокси-БД; для >150 устройств рекомендуется прямой опрос агента с сервера Zabbix.

## Проверка и диагностика (Troubleshooting)

```bash
# Локальная проверка метрик Zabbix Agent 2
sudo zabbix_agent2 -t oxidized.status
sudo zabbix_agent2 -t oxidized.version
sudo zabbix_agent2 -t oxidized.web.version
sudo zabbix_agent2 -t 'systemd.unit.info[oxidized.service,ActiveState]'

# Ручной тестовый запуск хука
sudo -u oxidized OX_EVENT=node_success OX_NODE_NAME=test-sw OX_NODE_IP=10.0.0.1 OX_JOB_STATUS=success OX_JOB_TIME=1.2 /usr/local/bin/oxidized-zabbix-hook

# Логи сервиса Oxidized
journalctl -u oxidized -f
```

Частые проблемы:
- `Permission denied` на `/var/lib/oxidized-zabbix`: проверьте владельца и права (`<oxidized_user>:zabbix`, `2750`).
- `Unsupported item key`: проверьте `/etc/zabbix/zabbix_agent2.d/userparameter_oxidized.conf` и строку `Include=/etc/zabbix/zabbix_agent2.d/*.conf` в `/etc/zabbix/zabbix_agent2.conf`.
- `install.sh` создаёт резервные копии `config` (`config.bak.<timestamp>`), в которых могут содержаться пароли устройств — удалите старые копии после проверки.

## Обновление

Повторно запустите `install.sh` (или `curl ... | sudo bash`) для безопасного обновления скриптов и хука, затем переимпортируйте `zabbix/template_oxidized.yaml` в Zabbix UI с галочками **Update existing** и **Create new**.

## Удаление

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/uninstall.sh | sudo bash -s -- --purge-state
```

Доступные флаги: `--oxidized-config PATH`, `--service NAME`, `--state-dir PATH`, `--ref REF`, `--purge-state`.

## Разработка и тесты

```bash
python3 -B -m unittest discover -s tests -v
```

Распространяется по лицензии [MIT](LICENSE).
