# Шаблон Zabbix и интеграция для Oxidized

**Язык:** [English](README.md) | **Русский**

Готовое решение для мониторинга **Oxidized** (нативная установка с `systemd` на Ubuntu / Debian) через **Zabbix Agent 2 (Passive)**, совместимое с **Zabbix 7.0, 7.4, 8.0 и 8.2**.

## Архитектура

Интеграция работает без необходимости включать `oxidized-web` или открывать входящие порты Zabbix Trapper (`10051`):

1. **Oxidized `exec` hook** (`scripts/oxidized-zabbix-hook` -> `/usr/local/bin/oxidized-zabbix-hook`) вызывается на события `node_success`, `node_fail`, `post_store`, `nodes_done` и атомарно сохраняет состояние каждого устройства и статистику циклов в `/var/lib/oxidized-zabbix/`.
2. **Коллектор для Zabbix Agent 2** (`scripts/oxidized-zabbix-collector` -> `/usr/local/bin/oxidized-zabbix-collector`) вызывается через `UserParameter=oxidized.status` и отдаёт компактный JSON со сводкой и состоянием всех узлов.
3. **Универсальный шаблон Zabbix** ([`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml), схема экспорта `7.0` — поддерживается напрямую в Zabbix 7.0 и автоматически конвертируется при импорте в 7.4, 8.0 и 8.2) опрашивает master-метрику `oxidized.status` (`history: 0` — сырой JSON не сохраняется в БД), проверяет статус `systemd` юнита `oxidized.service`, через Low-Level Discovery (LLD) автоматически создаёт зависимые метрики и триггеры по каждому устройству, а также включает 2-страничный дашборд **Oxidized Overview** (**Overview** + интерактивный **Devices**).

## Отслеживаемые события и приоритеты триггеров

| Триггер | Приоритет | Условие |
| --- | --- | --- |
| `Oxidized: Service {$OXIDIZED.SERVICE.NAME} is not active` | **High** | `systemd` юнит Oxidized не в состоянии `active` |
| `Oxidized: All devices failed backup` | **High** | Все отслеживаемые устройства завершились с ошибкой в последнем цикле |
| `Oxidized: Backup cycle stalled` | **High** | Событие `nodes_done` не приходило дольше `{$OXIDIZED.CYCLE.MAX_AGE}` (по умолчанию `7200` с) |
| `Oxidized [{#OX.NODE}]: Backup failed` | **Average** | Ошибка бэкапа (`fail`, `no_connection`, `timelimit`) на протяжении `{$OXIDIZED.FAIL.CONSECUTIVE}` попыток; в имени события выводятся IP и текст ошибки `OX_ERR_REASON` |
| `Oxidized: No backup cycle has completed yet` | **Warning** | Мониторинг работает дольше `{$OXIDIZED.CYCLE.MAX_AGE}`, но ни один цикл `nodes_done` ещё не завершился |
| `Oxidized [{#OX.NODE}]: Backup is outdated` | **Warning** | Последний успешный бэкап старше `{$OXIDIZED.BACKUP.MAX_AGE}` (по умолчанию `86400` с). Зависит от триггера доступности сервиса |
| `Oxidized [{#OX.NODE}]: Never backed up successfully` | **Warning** | Устройство ни разу не было успешно забэкаплено с начала мониторинга |
| `Oxidized [{#OX.NODE}]: Configuration changed` | **Info** | Сработал `post_store` (зафиксировано изменение конфигурации и Git-коммит; авто-закрытие на следующем опросе) |
| `Oxidized [{#OX.NODE}]: Slow backup fetch` | **Info** | Два последних опроса устройства длились дольше `{$OXIDIZED.JOB.MAX_TIME}` (по умолчанию `180` с) |

## Установка

### 1. Установка на сервер Oxidized (Ubuntu / Debian)

**Быстрая установка одной командой (без скачивания git-репозитория):**

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash
```

Неинтерактивная установка одной командой (принять авто-определённые параметры):

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/install.sh | sudo bash -s -- --yes
```

Либо установка через клонирование репозитория:

```bash
git clone https://github.com/qwertykolea/zabbix-template-Oxidized.git
cd zabbix-template-Oxidized
sudo ./install.sh
```

Скрипт `install.sh` автоматически:
- Определяет `systemd`-сервис Oxidized, системного пользователя и путь к `config` (`~/.config/oxidized/config` или `/etc/oxidized/config`).
- Устанавливает `/usr/local/bin/oxidized-zabbix-hook` и `/usr/local/bin/oxidized-zabbix-collector`.
- Настраивает права на `/var/lib/oxidized-zabbix` (`<oxidized_user>:<zabbix_group>`, права `2750`).
- Добавляет `/etc/zabbix/zabbix_agent2.d/oxidized.conf`.
- Делает резервную копию `config` Oxidized, аккуратно добавляет хук `zabbix_monitoring` (сохраняя комментарии и теги `!ruby/regexp`) и проверяет синтаксис YAML через `ruby`.
- Проверяет работу коллектора от имени пользователя `zabbix` и перезапускает `zabbix-agent2` и `oxidized`.

Доступные флаги установщика:
- `--oxidized-config PATH` — явный путь к файлу конфигурации Oxidized
- `--oxidized-user USER` — явный пользователь, от которого запущен Oxidized
- `--service NAME` — имя `systemd`-сервиса (по умолчанию определяется автоматически)
- `--state-dir PATH` — каталог хранения состояния (по умолчанию `/var/lib/oxidized-zabbix`)
- `--no-restart` — не перезапускать сервисы после установки
- `--yes`, `-y` — неинтерактивный режим

### 2. Импорт шаблона на сервер Zabbix (7.0 / 7.4 / 8.0 / 8.2)

1. В веб-интерфейсе Zabbix откройте **Data collection -> Templates -> Import**.
2. Выберите файл [`zabbix/template_oxidized.yaml`](zabbix/template_oxidized.yaml) и нажмите **Import**.
3. Откройте Linux-хост сервера Oxidized (**Data collection -> Hosts**) и привяжите шаблон **`Oxidized by Zabbix agent 2`**.

## Макросы шаблона

- `{$OXIDIZED.SERVICE.NAME}` — имя `systemd`-юнита Oxidized (по умолчанию `oxidized.service`)
- `{$OXIDIZED.CYCLE.MAX_AGE}` — максимальный интервал без `nodes_done` в секундах (по умолчанию `7200`)
- `{$OXIDIZED.BACKUP.MAX_AGE}` — максимальный возраст последнего успешного бэкапа узла в секундах (по умолчанию `86400`)
- `{$OXIDIZED.FAIL.CONSECUTIVE}` — число подряд идущих ошибок до срабатывания триггера по узлу (по умолчанию `1`)
- `{$OXIDIZED.JOB.MAX_TIME}` — порог длительности опроса узла в секундах (по умолчанию `180`)
- `{$OXIDIZED.LLD.LIFETIME}` — срок хранения пропавших устройств в Zabbix LLD (по умолчанию `7d`)
- `{$OXIDIZED.NODE.NAME.MATCHES}` / `{$OXIDIZED.NODE.NAME.NOT_MATCHES}` — regex-фильтры имён устройств
- `{$OXIDIZED.NODE.GROUP.MATCHES}` / `{$OXIDIZED.NODE.GROUP.NOT_MATCHES}` — regex-фильтры групп устройств

## Проверка после установки

```bash
# Проверка ответа агента локально на сервере Oxidized
sudo zabbix_agent2 -t oxidized.status

# Проверка метрики статуса systemd-сервиса
sudo zabbix_agent2 -t 'systemd.unit.info[oxidized.service,ActiveState]'

# Просмотр логов сервиса Oxidized
journalctl -u oxidized -f
```

## Удаление

```bash
curl -fsSL https://raw.githubusercontent.com/qwertykolea/zabbix-template-Oxidized/main/uninstall.sh | sudo bash -s -- --purge-state
```
