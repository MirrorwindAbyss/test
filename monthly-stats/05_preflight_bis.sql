-- =====================================================================
-- 05_preflight_bis.sql — под STATSMGR (или DBA) на PRIMARY. Только чтение.
-- Проверить допущения пакета на настоящих таблицах до включения задания.
-- =====================================================================
set linesize 220 pagesize 200 serveroutput on size unlimited
col table_name format a20
col index_name format a32
col locality format a8
col partitioning_type format a10
col subpartitioning_type format a10
col stattype_locked format a8
col incr format a6

prompt === 1. Таблицы CALLS_00_ текущего и следующего месяца: существуют? (январская нужна ДО ночи на 31.12) ===
select t.table_name, p.partitioning_type, p.subpartitioning_type, p.partition_count,
       p.def_subpartition_count subparts, s.stattype_locked, s.num_rows global_rows,
       dbms_stats.get_prefs('INCREMENTAL', t.owner, t.table_name) incr
  from dba_tables t
  join dba_part_tables p on p.owner = t.owner and p.table_name = t.table_name
  left join dba_tab_statistics s on s.owner = t.owner and s.table_name = t.table_name and s.object_type = 'TABLE'
 where t.owner = 'BIS'
   and t.table_name in ('CALLS_00_' || to_char(sysdate, 'MMYYYY'),
                        'CALLS_00_' || to_char(add_months(sysdate, 1), 'MMYYYY'))
 order by t.table_name;

prompt === 2. Индексы: LOCAL копируются пакетом; GLOBAL пакет НЕ собирает (отдельный контур) ===
select i.table_name, i.index_name, nvl(p.locality, 'GLOBAL(nonpart)') locality, i.num_rows, i.last_analyzed
  from dba_indexes i
  left join dba_part_indexes p on p.owner = i.owner and p.index_name = i.index_name
 where i.owner = 'BIS'
   and i.table_name in ('CALLS_00_' || to_char(sysdate, 'MMYYYY'),
                        'CALLS_00_' || to_char(add_months(sysdate, 1), 'MMYYYY'))
 order by i.table_name, i.index_name;

prompt === 3. Имена локальных индексов совпадают по шаблону <таблица>_... (нужно для копии между месяцами) ===
select index_name,
       case when index_name like table_name || '%' then 'OK' else 'НЕ ПО ШАБЛОНУ' end name_check
  from dba_part_indexes
 where owner = 'BIS' and locality = 'LOCAL'
   and table_name in ('CALLS_00_' || to_char(sysdate, 'MMYYYY'),
                      'CALLS_00_' || to_char(add_months(sysdate, 1), 'MMYYYY'));

prompt === 4. Состояние партиций (пакет сам определяет день по HIGH_VALUE) ===
exec statsmgr.monthly_stats.show('BIS', 'CALLS_00_')

prompt === 5. Размер вчерашней партиции (оценка времени сбора: ~300 МБ/с => ГБ/0.3/60 мин) ===
select segment_name, partition_name, round(sum(bytes) / power(1024, 3)) gb
  from dba_segments
 where owner = 'BIS' and segment_name = 'CALLS_00_' || to_char(sysdate - 1, 'MMYYYY')
   and partition_name like 'CALLS_' || to_char(sysdate - 1, 'YYYYMMDD') || '%'
 group by segment_name, partition_name
 order by 2;
