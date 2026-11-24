# Боевая миграция itcdb: 12.2 → 19.22

Пошаговый чек-лист. Отмечайте шаги `[x]`, вписывайте значения переменных в таблицу ниже и подставляйте их в команды вместо `<ИМЯ>`; `<ИМЯ+1>` означает значение плюс один.

## Исходные данные

| Что | Значение |
|---|---|
| Прод | srv-itcdb-1, SID `itc1`, db_name `itcdb`, unique `ITC1`, DBID 2027137785 |
| Новый сервер | srv-db-itc-1 (10.0.210.141), SID `itc3`, ASM: DATA / REDO1 / REDO2 |
| NFS | старый: `/mnt/u03`, новый: `/u04` (симлинк `/mnt/u03 → /u04`) |
| Архивлоги | `/u02/oracle/arch/itcdb/itcdb_1_<seq>_1000819136.dbf` |
| Приложения | сервис `itcprim`, сейчас ходят на 10.0.210.134 |

**Цепочка восстановления:** level 0 от 17.11 (2,96 ТБ, KEEP) + level 1 от 23.11 (26 ГБ, KEEP) + архивлоги с `START_SEQ` → `FINAL_SEQ` в окне.

## Тайминги из теста

| Этап | Время |
|---|---|
| Restore 81 ТБ | 20 ч 01 мин |
| Recover | ~3 лога / мин |
| Redo за сутки | ~75 логов ≈ 25 мин |
| Логи с 17.11 до 23.11 не нужны | −2,5 ч recover |
| dbupgrade | 25 мин 55 с |
| **Простой в окне** | **~1–1,5 ч** |

## Переменные

| Переменная | Значение | Откуда |
|---|---|---|
| `WINDOW` |  | дата и время переключения |
| `LEV1` | 2026-11-23 | дата level 1, ГГГГ-ММ-ДД (сейчас 23.11) |
| `CTL` |  | имя файла ctl_prod_* из шага 3.1 |
| `START_SEQ` |  | первый лог, нужный после level 1 (1.5) |
| `LAST_SEQ` |  | последний лог на момент restore (3.2) |
| `PREV_LAST` |  | последний применённый лог |
| `NEW_LAST` |  | новый последний лог при докатке |
| `FINAL_SEQ` |  | финальный лог в окне (6.1) |

## Правила на всё время миграции

- Шаги с меткой **[АРХИВЛОГИ]** — проверки наличия и целостности архивлогов, не пропускайте их.
- Шаги с меткой ⚠️ — критичные: без них нельзя идти дальше.
- На новом сервере проверяйте `echo $ORACLE_SID` — должно быть `itc3`.
- Перед RMAN: `export NLS_DATE_FORMAT='DD.MM.YYYY HH24:MI:SS'`.
- В SQL*Plus вставляйте команды без приглашений `SQL>`.

## 0. Решения и подготовка

*T-7 … T-4 · оба сервера*

- [ ] Тестировщики подтвердили работу приложений на тестовой БД.

- [ ] Согласованы дата и время окна: 2 часа плюс запас. Впишите в переменную `WINDOW`.

- [ ] Выбран способ переключения приложений: перенос IP `10.0.210.134` на новый сервер или смена адреса БД в приложениях.

- [ ] Назначены ответственные: остановка и запуск приложений, smoke-тест, решение GO / NO-GO.

- [ ] Порт 1521 открыт на новом сервере.

  *root · новый*

  ```bash
  firewall-cmd --list-ports
  firewall-cmd --permanent --add-port=1521/tcp
  firewall-cmd --reload
  ```

- [ ] В `sqlnet.ora` DB home нового сервера то же значение `ALLOWED_LOGON_VERSION`, что на проде. Для клиентов 11.2.0.3+ хватает 11, для 11.1–11.2.0.2 нужно 10.

  *oracle · новый*

  ```bash
  cat /u01/app/grid_home/12.2.0.1/network/admin/sqlnet.ora   # на старом: посмотреть значение
  cat >> /u01/app/oracle/product/19.3.0/dbhome_1/network/admin/sqlnet.ora <<'EOF'
  SQLNET.ALLOWED_LOGON_VERSION_SERVER=11
  SQLNET.ALLOWED_LOGON_VERSION_CLIENT=11
  EOF
  ```

- [ ] Из `listener.ora` GI убрана статическая запись `itc3_DGMGRL`.

  *grid · новый*

  ```bash
  grep -n -i -A8 "SID_LIST" $ORACLE_HOME/network/admin/listener.ora
  # удалить блок itc3_DGMGRL, затем:
  lsnrctl reload
  ```

- [ ] В `/u02` нового сервера свободно больше 2 ТБ под архивлоги.

  *новый*

  ```bash
  df -h /u02
  ```

## 1. Старый сервер: защита бэкапа и архивлогов

*T-4 и ежедневно · srv-itcdb-1*

> Цепочка: level 0 от 17.11 + level 1 от 23.11 + все архивлоги начиная с START_SEQ. Если пропадёт любое звено, докатывать будет нечего. Скрипт rman_backup.sh всегда выполняет DELETE OBSOLETE, а find в cron удаляет архивлоги с диска.

- [ ] ⚠️ Crontab: отключены level 0, оба `find` и `clean_trash.sh`. Level 1 и ARCH можно оставить.

  *oracle · старый*

  ```bash
  crontab -e
  # должно остаться:
  #5 0  * * 3,6 find /u02/oracle/rman/itcdb -type f -mtime +1  -exec rm -rf {} \;
  #5 1 * * 2,6 /u01/app/oracle/scripts/rman_backup.sh /u01/app/oracle/scripts/bisdb_HOT_lev0.par
  5 2 * * 1,5 /u01/app/oracle/scripts/rman_backup.sh /u01/app/oracle/scripts/bisdb_HOT_lev1.par
  5 8 * * * /u01/app/oracle/scripts/rman_backup.sh /u01/app/oracle/scripts/bisdb_ARCH.par
  #5 18 * * * /u01/app/oracle/scripts/clean_trash.sh
  #0 10 * * * find /u02/oracle/arch/itcdb -name "*.dbf" -type f -mtime +6 -delete
  ```

  **Проверка:** `crontab -l | grep -v '^#'` показывает только lev1 и ARCH.

- [ ] Сгенерировать KEEP пачками по 100 наборов на все ещё не помеченные level 0 и level 1 начиная с 17.11. По одному набору нельзя: controlfile ~585 МБ, и каждая команда читает его заново по несколько минут.

  *sqlplus · старый*

  ```sql
  set pages 0 lines 4000 long 100000 feedback off heading off trimspool on
  spool /mnt/u03/arch/keep_batch.rman
  with k as (
    select distinct s.recid
    from v$backup_set s
    join v$backup_piece p on p.set_stamp = s.set_stamp and p.set_count = s.set_count
    where s.backup_type = 'I' and s.incremental_level in (0,1)
      and s.completion_time >= date '2026-11-17' and p.status = 'A'
      and s.keep = 'NO'
  ),
  g as (select recid, ceil(row_number() over (order by recid) / 100) grp from k)
  select 'change backupset '||listagg(recid, ',') within group (order by recid)||' keep until time ''sysdate+30'';'
  from g group by grp order by grp;
  spool off
  exit
  ```

- [ ] Применить KEEP в фоне. Повторять после каждого нового level 1 (пн и пт в 02:05): запрос возьмёт только новые наборы.

  *oracle · старый*

  ```bash
  wc -l /mnt/u03/arch/keep_batch.rman
  nohup rman target / cmdfile=/mnt/u03/arch/keep_batch.rman log=/mnt/u03/arch/keep_batch.log > /dev/null 2>&1 &
  grep -c "keep attributes for the backup are changed" /mnt/u03/arch/keep_batch.log
  grep "RMAN-" /mnt/u03/arch/keep_batch.log | head
  ```

  **Проверка:** счётчик растёт, ошибок RMAN нет. Пачка из 100 наборов может идти долго — это нормально.

- [ ] ⚠️ Level 0 от 17.11 и level 1 от `LEV1` полные и под KEEP.

  *sqlplus · старый*

  ```sql
  select s.incremental_level lvl,
         count(distinct d.file#) files,
         min(s.keep) keep_all,
         to_char(min(d.completion_time),'dd.mm hh24:mi') first_piece,
         to_char(max(d.completion_time),'dd.mm hh24:mi') last_piece
  from v$backup_datafile d
  join v$backup_set   s on s.set_stamp = d.set_stamp and s.set_count = d.set_count
  join v$backup_piece p on p.set_stamp = d.set_stamp and p.set_count = d.set_count
  where p.status = 'A' and d.file# > 0
    and ( (s.incremental_level = 0 and d.completion_time between date '2026-11-17' and date '2026-11-20')
       or (s.incremental_level = 1 and d.completion_time >= date '<LEV1>'
                                   and d.completion_time <  date '<LEV1>' + 2) )
  group by s.incremental_level
  order by 1;
  ```

  **Проверка:** две строки: lvl 0 — 559 файлов, KEEP_ALL = YES; lvl 1 — 559 файлов, KEEP_ALL = YES.

- [ ] **[АРХИВЛОГИ]** Определить `START_SEQ`: первый архивлог, нужный после level 1 от `LEV1`. Логи до него не понадобятся.

  *sqlplus · старый*

  ```sql
  set numwidth 20 lines 250
  with b as (
    select min(checkpoint_change#) start_scn,
           greatest(max(absolute_fuzzy_change#), max(checkpoint_change#)) need_scn
    from v$backup_datafile
    where incremental_level = 1 and file# > 0
      and completion_time >= date '<LEV1>' and completion_time < date '<LEV1>' + 2
  )
  select b.start_scn, b.need_scn,
    (select min(sequence#) from v$archived_log where dest_id = 1
       and b.start_scn between first_change# and next_change# - 1) start_seq,
    (select max(sequence#) from v$archived_log where dest_id = 1
       and b.need_scn  between first_change# and next_change# - 1) end_seq,
    (select max(sequence#) from v$archived_log where dest_id = 1) last_now
  from b;
  ```

  **Проверка:** START_SEQ и END_SEQ не пустые. START_SEQ впишите в панель переменных.

- [ ] **[АРХИВЛОГИ]** Ежедневно: в controlfile нет дыр и удалённых логов начиная с START_SEQ.

  *sqlplus · старый*

  ```sql
  select min(sequence#) min_seq, max(sequence#) max_seq,
         count(distinct sequence#) cnt,
         max(sequence#) - min(sequence#) + 1 expected,
         sum(case when deleted = 'YES' or status <> 'A' then 1 else 0 end) gone
  from v$archived_log
  where dest_id = 1 and sequence# >= <START_SEQ>;
  ```

  **Проверка:** MIN_SEQ = START_SEQ, CNT = EXPECTED, GONE = 0.

- [ ] **[АРХИВЛОГИ]** Ежедневно: все логи от START_SEQ до текущего физически лежат на диске. Controlfile не видит удаления через `find`, поэтому проверяем сами файлы.

  *oracle · старый*

  ```bash
  LAST=$(sqlplus -s / as sysdba <<'EOF'
  set heading off feedback off pages 0
  select max(sequence#) from v$archived_log where dest_id = 1;
  EOF
  )
  LAST=$(echo $LAST | tr -d ' ')
  for s in $(seq <START_SEQ> $LAST); do
    [ -f /u02/oracle/arch/itcdb/itcdb_1_${s}_1000819136.dbf ] || echo "НЕТ НА ДИСКЕ: $s"
  done; echo "проверено до $LAST"
  ```

  **Проверка:** кроме «проверено до N» вывода нет.

  > ⚠️ Если какого-то лога нет на диске, проверьте, есть ли он в бэкапе (шаг 1.8). Если нет и там, цепочка оборвана: нужен новый level 1 или level 0.

- [ ] **[АРХИВЛОГИ]** Вторая копия: какие логи с START_SEQ есть в бэкапах архивлогов.

  *sqlplus · старый*

  ```sql
  select min(r.sequence#) min_seq, max(r.sequence#) max_seq,
         count(distinct r.sequence#) cnt
  from v$backup_redolog r
  join v$backup_piece p on p.set_stamp = r.set_stamp and p.set_count = r.set_count
  where p.status = 'A' and r.sequence# >= <START_SEQ>;
  ```

  **Проверка:** справочно: каждый лог должен быть хотя бы в одном месте — на диске (1.7) или в бэкапе.

- [ ] По желанию: preupgrade.jar на проде. Его `postupgrade_fixups.sql` понадобится в окне.

  *oracle · старый*

  ```bash
  mkdir -p /mnt/u03/arch/preupgrade
  $ORACLE_HOME/jdk/bin/java -jar /mnt/u03/arch/preupgrade.jar FILE TEXT DIR /mnt/u03/arch/preupgrade
  ```

- [ ] Ежедневно следить за местом: архивлоги теперь копятся на диске.

  *старый*

  ```bash
  df -h /u02
  du -sh /u02/oracle/arch/itcdb
  ```

## 2. Удаление тестовой БД

*T-3, утро · srv-db-itc-1*

- [ ] Снять БД с Oracle Restart.

  *oracle · новый*

  ```bash
  srvctl stop database -db ITC1
  srvctl remove database -db ITC1 -noprompt
  ```

- [ ] ⚠️ Удалить БД через SQL*Plus.

  *sqlplus · новый*

  ```sql
  startup mount restrict exclusive;
  drop database;
  exit
  ```

  > ⛔ Никогда не используйте RMAN DROP DATABASE INCLUDING BACKUPS: удалятся бэкапы на NFS.

- [ ] Убрать хвосты. Прод-логи `*_1000819136.dbf` не трогать.

  *oracle · новый*

  ```bash
  rm -rf /u02/oracle/arch/itcdb_test/*
  rm -rf /u02/oracle/flashback/itcdb/*
  ls /u02/oracle/arch/itcdb | grep -v "_1000819136.dbf" | xargs -I{} rm -f /u02/oracle/arch/itcdb/{}
  rm -f $ORACLE_HOME/dbs/inititc3.ora $ORACLE_HOME/dbs/spfileitc3.ora*
  ```

- [ ] ASM пуст, DATA снова почти свободна.

  *grid · новый*

  ```bash
  asmcmd ls +DATA/ITC1/ ; asmcmd ls +REDO1/ITC1/ ; asmcmd ls +REDO2/ITC1/
  asmcmd lsdg
  ```

## 3. Controlfile и копирование логов

*T-3 · srv-itcdb-1*

- [ ] Свежий бэкап controlfile. Он должен быть сделан после level 1, чтобы знать о нём. Имя файла впишите в `CTL`.

  *rman · старый*

  ```
  rman target /
  sql 'alter system archive log current';
  backup current controlfile format '/mnt/u03/arch/ctl_prod_%U' tag CTL_PROD;
  exit
  ls -lt /mnt/u03/arch/ctl_prod_* | head -1
  ```

- [ ] Последний заархивированный лог. Впишите `LAST_SEQ`.

  *sqlplus · старый*

  ```sql
  select max(sequence#) last_seq from v$archived_log where dest_id = 1;
  ```

- [ ] **[АРХИВЛОГИ]** Все логи START_SEQ…LAST_SEQ на диске перед копированием.

  *oracle · старый*

  ```bash
  for s in $(seq <START_SEQ> <LAST_SEQ>); do
    [ -f /u02/oracle/arch/itcdb/itcdb_1_${s}_1000819136.dbf ] || echo "НЕТ: $s"
  done; echo "проверка завершена"
  ```

  **Проверка:** кроме «проверка завершена» вывода нет.

- [ ] Скопировать логи на NFS в 8 потоков.

  *oracle · старый*

  ```bash
  mkdir -p /mnt/u03/arch_roll
  seq <START_SEQ> <LAST_SEQ> | \
    xargs -P 8 -I{} rsync -a /u02/oracle/arch/itcdb/itcdb_1_{}_1000819136.dbf /mnt/u03/arch_roll/
  ```

- [ ] **[АРХИВЛОГИ]** На NFS ровно столько файлов, сколько sequence в диапазоне.

  *oracle · старый*

  ```bash
  ls /mnt/u03/arch_roll/itcdb_1_*_1000819136.dbf | wc -l
  echo $(( <LAST_SEQ> - <START_SEQ> + 1 ))   # должно совпасть
  ```

## 4. Restore на новом сервере

*T-3, ~21 ч · srv-db-itc-1*

- [ ] Архивлоги на локальный диск.

  *oracle · новый*

  ```bash
  ls /u04/arch_roll/*.dbf | xargs -P 8 -I{} rsync -a {} /u02/oracle/arch/itcdb/
  ```

- [ ] **[АРХИВЛОГИ]** Наличие и размеры на новом сервере. Список размеров кладём на NFS для сверки.

  *oracle · новый*

  ```bash
  cd /u02/oracle/arch/itcdb
  for s in $(seq <START_SEQ> <LAST_SEQ>); do
    f=itcdb_1_${s}_1000819136.dbf
    [ -f $f ] && echo "$f $(stat -c%s $f)" || echo "НЕТ $s"
  done > /u04/arch_roll/sizes_new.txt
  grep -c "^НЕТ" /u04/arch_roll/sizes_new.txt   # должно быть 0
  ```

- [ ] **[АРХИВЛОГИ]** Сверка размеров с оригиналами. Ловит оборванные копии.

  *oracle · старый*

  ```bash
  while read f size; do
    [ "$f" = "НЕТ" ] && { echo "НЕТ НА НОВОМ: $size"; continue; }
    [ "$(stat -c%s /u02/oracle/arch/itcdb/$f)" = "$size" ] || echo "РАЗМЕР ОТЛИЧАЕТСЯ: $f"
  done < /mnt/u03/arch_roll/sizes_new.txt; echo "сравнение завершено"
  ```

  **Проверка:** кроме «сравнение завершено» вывода нет.

- [ ] Экземпляр в NOMOUNT.

  *oracle · новый*

  ```bash
  export ORACLE_SID=itc3
  export NLS_DATE_FORMAT='DD.MM.YYYY HH24:MI:SS'
  sqlplus / as sysdba <<'EOF'
  create spfile from pfile='/home/oracle/itc1_test/init_test.ora';
  startup nomount;
  EOF
  ```

- [ ] Controlfile, mount, настройка RMAN, каталогизация логов.

  *rman · новый*

  ```
  rman target /
  restore controlfile from '/mnt/u03/arch/<CTL>';
  alter database mount;
  configure controlfile autobackup off;
  configure snapshot controlfile name to '/home/oracle/itc1_test/snapcf_itc3.f';
  configure channel device type disk clear;
  configure device type disk parallelism 32 backup type to compressed backupset;
  configure archivelog deletion policy to none;
  crosscheck archivelog all;
  catalog start with '/u02/oracle/arch/itcdb/' noprompt;
  ```

- [ ] **[АРХИВЛОГИ]** RMAN видит все логи диапазона и может их прочитать.

  *rman · новый*

  ```
  list archivelog sequence between <START_SEQ> and <LAST_SEQ> thread 1;
  validate archivelog sequence between <START_SEQ> and <LAST_SEQ> thread 1;
  ```

  **Проверка:** все логи со статусом A по пути /u02/oracle/arch/itcdb/, validate без ошибок.

- [ ] ⚠️ Preview: RMAN берёт level 0 от 17.11 **и** level 1 от `LEV1`.

  *rman · новый*

  ```
  run { set until sequence <LAST_SEQ+1> thread 1; restore database preview summary; }
  exit
  ```

  **Проверка:** в списке HOT_BACKUP_INC_LEV0 с LV 0 от 17–19.11 и наборы LV 1 от LEV1; Media recovery start SCN около START_SCN из шага 1.5; нет RMAN-06023 / 06025 / 06100.

  > ⛔ Если нет наборов LV 1 — controlfile старше level 1 или level 1 не под KEEP: повторите 1.3 и 3.1. Если «datafile N will be created automatically» — RMAN не видит бэкап, остановитесь.

- [ ] Restore + recover в фоне. RMAN восстановит level 0, применит level 1, затем архивлоги.

  *oracle · новый*

  ```bash
  cat > /home/oracle/itc1_test/restore_prod.rman <<'EOF'
  run {
    set until sequence <LAST_SEQ+1> thread 1;
    set newname for database to '+DATA';
    restore database;
    switch datafile all;
    switch tempfile all;
    recover database;
  }
  EOF
  cd /home/oracle/itc1_test
  nohup rman target / cmdfile=restore_prod.rman log=restore_prod.log > /dev/null 2>&1 &
  ```

- [ ] Мониторинг.

  *новый*

  ```bash
  tail -f /home/oracle/itc1_test/restore_prod.log
  
  -- sqlplus:
  select round(sofar/totalwork*100,1) pct, round(time_remaining/3600,1) hours_left
  from v$session_longops
  where opname like 'RMAN: aggregate input%' and sofar <> totalwork;
  ```

- [ ] Level 1 действительно применился при recover.

  *oracle · новый*

  ```bash
  grep -i -E "incremental datafile backup set restore|restored backup piece|media recovery complete" \
    /home/oracle/itc1_test/restore_prod.log | tail -5
  
  -- sqlplus:
  select operation, status, to_char(start_time,'dd.mm hh24:mi') s, to_char(end_time,'dd.mm hh24:mi') e
  from v$rman_status where operation in ('RESTORE','RECOVER','INCREMENTAL BACKUP RESTORE')
  order by start_time desc fetch first 3 rows only;
  ```

  **Проверка:** есть строки про incremental restore и media recovery complete.

- [ ] ⚠️ В логе `Finished recover`. БД оставлена в MOUNT. Впишите `PREV_LAST` = `LAST_SEQ` и добавьте запись в журнал.

  > ⚠️ Не открывать БД до окна: после open resetlogs докатывать логи уже нельзя.

## 5. Ежедневная докатка

*T-2 … T-0 · оба сервера*

> Повторять раз в день и обязательно за 1–2 часа до окна. После каждой докатки: запись в журнал, PREV_LAST = NEW_LAST. Отметки этого этапа сбрасывайте перед следующим кругом.

- [ ] Новый последний лог на проде. Впишите `NEW_LAST`.

  *sqlplus · старый*

  ```sql
  alter system archive log current;
  select max(sequence#) from v$archived_log where dest_id = 1;
  ```

- [ ] **[АРХИВЛОГИ]** Новые логи на диске прода.

  *oracle · старый*

  ```bash
  for s in $(seq <PREV_LAST+1> <NEW_LAST>); do
    [ -f /u02/oracle/arch/itcdb/itcdb_1_${s}_1000819136.dbf ] || echo "НЕТ: $s"
  done; echo "проверка завершена"
  ```

- [ ] Скопировать новые логи.

  *старый → новый*

  ```bash
  # старый сервер
  seq <PREV_LAST+1> <NEW_LAST> | \
    xargs -P 8 -I{} rsync -a /u02/oracle/arch/itcdb/itcdb_1_{}_1000819136.dbf /mnt/u03/arch_roll/
  # новый сервер
  ls /u04/arch_roll/*.dbf | xargs -P 8 -I{} rsync -a {} /u02/oracle/arch/itcdb/
  ```

- [ ] **[АРХИВЛОГИ]** Наличие и размеры на новом сервере, сверка со старым.

  *новый, затем старый*

  ```bash
  # новый сервер
  cd /u02/oracle/arch/itcdb
  for s in $(seq <PREV_LAST+1> <NEW_LAST>); do
    f=itcdb_1_${s}_1000819136.dbf
    [ -f $f ] && echo "$f $(stat -c%s $f)" || echo "НЕТ $s"
  done > /u04/arch_roll/sizes_new.txt
  grep -c "^НЕТ" /u04/arch_roll/sizes_new.txt
  
  # старый сервер
  while read f size; do
    [ "$f" = "НЕТ" ] && { echo "НЕТ НА НОВОМ: $size"; continue; }
    [ "$(stat -c%s /u02/oracle/arch/itcdb/$f)" = "$size" ] || echo "РАЗМЕР ОТЛИЧАЕТСЯ: $f"
  done < /mnt/u03/arch_roll/sizes_new.txt; echo "сравнение завершено"
  ```

  **Проверка:** 0 отсутствующих, расхождений размеров нет.

- [ ] Каталогизация и recover до нового лога.

  *rman · новый*

  ```
  rman target /
  catalog start with '/u02/oracle/arch/itcdb/' noprompt;
  list archivelog sequence between <PREV_LAST+1> and <NEW_LAST> thread 1;
  run { set until sequence <NEW_LAST+1> thread 1; recover database; }
  ```

  **Проверка:** `media recovery complete`. При RMAN-06054 докопировать указанный лог и повторить.

- [ ] ⚠️ Последняя докатка выполнена за 1–2 часа до окна.

### Журнал докаток

Одна строка на каждую докатку. После записи перенесите `NEW_LAST` в `PREV_LAST`.

| Когда | С sequence | По sequence | Логов | Минут | Заметка |
|---|---|---|---|---|---|
| | | | | | |
| | | | | | |
| | | | | | |
| | | | | | |
| | | | | | |

## 6. Окно переключения

*T-0, ~1–1,5 ч · оба сервера*

- [ ] 6.1 Остановить приложения, убедиться, что пользовательских сессий нет. Отключить автозапуск на старом сервере.

  *oracle · старый*

  ```bash
  crontab -l > /home/oracle/crontab_before_migration.txt
  crontab -r
  srvctl disable database -d itc1
  ```

- [ ] ⚠️ 6.1 Последняя архивация в RESTRICT и остановка прода. Впишите `FINAL_SEQ`.

  *sqlplus · старый*

  ```sql
  shutdown immediate;
  startup restrict;
  alter system archive log current;
  alter system archive log current;
  select max(sequence#) from v$archived_log where dest_id = 1;
  shutdown immediate;
  exit
  ```

  > ⚠️ С этого момента старая БД — точка отката. Не открывать её на запись.

- [ ] 6.2 Скопировать последние логи.

  *старый → новый*

  ```bash
  # старый сервер
  seq <PREV_LAST+1> <FINAL_SEQ> | \
    xargs -P 8 -I{} rsync -a /u02/oracle/arch/itcdb/itcdb_1_{}_1000819136.dbf /mnt/u03/arch_roll/
  # новый сервер
  ls /u04/arch_roll/*.dbf | xargs -P 8 -I{} rsync -a {} /u02/oracle/arch/itcdb/
  ```

- [ ] ⚠️ **[АРХИВЛОГИ]** 6.2 Все финальные логи на новом сервере, размеры совпадают.

  *новый, затем старый*

  ```bash
  # новый сервер
  cd /u02/oracle/arch/itcdb
  for s in $(seq <PREV_LAST+1> <FINAL_SEQ>); do
    f=itcdb_1_${s}_1000819136.dbf
    [ -f $f ] && echo "$f $(stat -c%s $f)" || echo "НЕТ $s"
  done > /u04/arch_roll/sizes_new.txt
  grep -c "^НЕТ" /u04/arch_roll/sizes_new.txt
  
  # старый сервер
  while read f size; do
    [ "$f" = "НЕТ" ] && { echo "НЕТ НА НОВОМ: $size"; continue; }
    [ "$(stat -c%s /u02/oracle/arch/itcdb/$f)" = "$size" ] || echo "РАЗМЕР ОТЛИЧАЕТСЯ: $f"
  done < /mnt/u03/arch_roll/sizes_new.txt; echo "сравнение завершено"
  ```

  **Проверка:** 0 отсутствующих, расхождений нет.

- [ ] 6.2 Финальный recover.

  *rman · новый*

  ```
  rman target /
  catalog start with '/u02/oracle/arch/itcdb/' noprompt;
  list archivelog sequence between <PREV_LAST+1> and <FINAL_SEQ> thread 1;
  run { set until sequence <FINAL_SEQ+1> thread 1; recover database; }
  exit
  ```

- [ ] ⚠️ 6.2 Проверка консистентности. Если не прошла, стоп: прод остаётся нетронутым.

  *sqlplus · новый*

  ```sql
  select fuzzy, count(*) from v$datafile_header group by fuzzy;
  select checkpoint_change#, count(*) from v$datafile_header group by checkpoint_change#;
  select count(*) from v$recover_file;
  -- последний применённый лог должен быть FINAL_SEQ:
  select max(sequence#) from v$archived_log where dest_id = 1 and applied = 'YES';
  select max(sequence#) from v$log_history;
  ```

  **Проверка:** NO 559, одна строка SCN, 0, последний лог в v$log_history = .

- [ ] 6.3 Каталог для redo в ASM.

  *grid · новый*

  ```bash
  asmcmd mkdir +REDO1/ITC1/ONLINELOG
  ```

- [ ] 6.3 Сгенерировать команды переименования redo. Выполнять отдельным блоком.

  *sqlplus · новый*

  ```sql
  set lines 250 pages 0 feedback off
  spool /home/oracle/itc1_test/rename_redo.sql
  select 'alter database rename file '''||member||''' to ''+REDO1/ITC1/ONLINELOG/redo'||lpad(group#,2,'0')||'.log'';' from v$logfile where type = 'ONLINE' order by group#;
  spool off
  ```

- [ ] 6.3 Применить переименование и удалить standby logs.

  *sqlplus · новый*

  ```sql
  set feedback on pages 100
  @/home/oracle/itc1_test/rename_redo.sql
  alter database drop standby logfile group 10;
  alter database drop standby logfile group 11;
  alter database drop standby logfile group 12;
  alter database drop standby logfile group 13;
  alter database drop standby logfile group 14;
  alter database drop standby logfile group 15;
  select group#, type, member from v$logfile order by 1;
  ```

  **Проверка:** 5 групп ONLINE в +REDO1, STANDBY нет.

- [ ] ⚠️ 6.3 Открыть в режиме UPGRADE.

  *sqlplus · новый*

  ```sql
  alter database open resetlogs upgrade;
  select status from v$instance;
  exit
  ```

  **Проверка:** OPEN MIGRATE.

- [ ] 6.4 Апгрейд словаря (~26 мин).

  *oracle · новый*

  ```bash
  mkdir -p /home/oracle/itc1_test/upg_prod
  cd $ORACLE_HOME/bin
  ./dbupgrade -n 8 -l /home/oracle/itc1_test/upg_prod
  cat /home/oracle/itc1_test/upg_prod/upg_summary.log
  ```

  **Проверка:** все компоненты UPGRADED, ошибок нет.

- [ ] 6.5 Старт и перекомпиляция. Если делали preupgrade, выполнить fixups.

  *sqlplus · новый*

  ```sql
  startup;
  @?/rdbms/admin/utlrp.sql
  select comp_id, version, status from dba_registry order by 1;
  select count(*) from dba_objects where status = 'INVALID';
  -- если был preupgrade:
  @/mnt/u03/arch/preupgrade/postupgrade_fixups.sql
  ```

  **Проверка:** все VALID, инвалидов около 11.

- [ ] 6.5 Timezone. После apply обязательно выйти из sqlplus.

  *sqlplus · новый*

  ```sql
  @?/rdbms/admin/utltz_upg_check.sql
  @?/rdbms/admin/utltz_upg_apply.sql
  exit
  ```

- [ ] 6.5 В новой сессии: проверка TZ, второй член redo, temp, directory, задания.

  *sqlplus · новый*

  ```sql
  select * from v$timezone_file;
  begin
    for r in (select group# from v$log) loop
      execute immediate 'alter database add logfile member ''+REDO2'' to group '||r.group#;
    end loop;
  end;
  /
  select group#, member from v$logfile order by 1;
  select file_name, round(bytes/1024/1024/1024) gb from dba_temp_files;
  -- alter database tempfile '<имя>' resize 500G;
  -- alter database tempfile '<имя>' autoextend on maxsize unlimited;
  select directory_name, directory_path from dba_directories where directory_path like '%12.2.0.1%';
  alter system reset job_queue_processes scope=spfile;
  exit
  ```

  **Проверка:** TZ 42, в v$logfile 10 строк.

- [ ] 6.5 Datapatch.

  *oracle · новый*

  ```bash
  $ORACLE_HOME/OPatch/datapatch -verbose
  ```

  **Проверка:** nothing to apply.

- [ ] 6.6 spfile в ASM.

  *sqlplus · новый*

  ```sql
  create pfile='/home/oracle/itc1_test/init_prod_final.ora' from spfile;
  create spfile='+DATA/ITC1/spfileitc3.ora' from pfile='/home/oracle/itc1_test/init_prod_final.ora';
  shutdown immediate;
  exit
  ```

- [ ] 6.6 Oracle Restart и сервис itcprim.

  *oracle · новый*

  ```bash
  cd $ORACLE_HOME/dbs
  mv spfileitc3.ora spfileitc3.ora.bak
  echo "spfile='+DATA/ITC1/spfileitc3.ora'" > inititc3.ora
  [ -f orapwitc3 ] || cp orapwitc1 orapwitc3
  
  srvctl add database -db ITC1 -dbname itcdb -instance itc3 \
    -oraclehome /u01/app/oracle/product/19.3.0/dbhome_1 \
    -spfile '+DATA/ITC1/spfileitc3.ora' \
    -pwfile /u01/app/oracle/product/19.3.0/dbhome_1/dbs/orapwitc3 \
    -diskgroup "DATA,REDO1,REDO2" -role PRIMARY -startoption OPEN -stopoption IMMEDIATE
  srvctl start database -db ITC1
  srvctl add service -db ITC1 -service itcprim -role PRIMARY
  srvctl start service -db ITC1 -service itcprim
  lsnrctl status | grep -i -A1 itcprim
  ```

  **Проверка:** job_queue_processes не 0, БД OPEN, сервис itcprim READY.

- [ ] 6.7 Переключить приложения: перенести IP 10.0.210.134 или поменять адрес в конфигурации.

  *сеть / приложения*

  ```bash
  sqlplus system@//<адрес приложения>:1521/itcprim
  ```

- [ ] ⚠️ 6.7 Smoke-тест приложением: вход, ключевые операции, запись данных. Решение GO / NO-GO.

## 7. После переключения

*T+0 … T+2 · srv-db-itc-1*

- [ ] ⚠️ Бэкапы на новом сервере: адаптировать rman_backup.sh (новые пути, DELETE OBSOLETE с окном не меньше 7 дней), включить ARCH сразу, первый level 0 в ближайшую ночь.

- [ ] Статистика вне пиковой нагрузки.

  *sqlplus · новый*

  ```sql
  exec dbms_stats.gather_dictionary_stats(degree => 16);
  exec dbms_stats.gather_fixed_objects_stats;
  ```

- [ ] Смонтировать `/backup` и `/backup_bd_itc` для EXPDP_ITC и ITC_EXPORTS.

- [ ] Мониторинг: alert.log, место в ASM и /u02, рост архивлогов.

- [ ] Старый сервер выключен и нетронут 1–2 недели.

## 8. Закрытие

*T+7 … T+14*

- [ ] После стабильной работы поднять compatible и перезапустить БД.

  *sqlplus · новый*

  ```sql
  alter system set compatible='19.0.0' scope=spfile;
  ```

  > ⛔ После этого откатиться на 12.2 нельзя.

- [ ] Снять KEEP со старых бэкапов и освободить NFS.

- [ ] Вывести старый сервер из эксплуатации.

## Откат

| Когда | Действия |
|---|---|
| До open resetlogs (шаг 6.3) | Новую БД не трогаем. На старом: `startup`, `srvctl enable database -d itc1`, вернуть crontab из `/home/oracle/crontab_before_migration.txt`, включить приложения. |
| После open, но до записи приложениями | То же самое. Новую БД удалить и повторить миграцию позже. |
| После начала записи в новую БД | Откат на старый сервер только с потерей новых данных. Решать вместе с владельцами системы. |
