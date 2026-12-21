-- =====================================================================
-- 07_monitor.sql — ежедневный контроль. Primary: под STATSMGR.
-- Блок «standby» выполнить на BIS6 (статистика приходит туда через redo).
-- =====================================================================
set linesize 220 pagesize 200
col status format a10
col errors format a90 trunc
col table_name format a20
col partition_name format a16
col action format a20
col message format a80 trunc

prompt === запуски задания ===
select to_char(log_date, 'YYYY-MM-DD HH24:MI') started, status, run_duration, error#, errors
  from user_scheduler_job_run_details
 where job_name = 'MONTHLY_STATS_DAILY'
 order by log_date desc fetch first 7 rows only;

prompt === последний прогон: всё, кроме построчных COPY OK ===
select table_name, partition_name, action, status, num_rows, secs, message
  from monthly_stats_last_run
 where not (action = 'COPY' and status = 'OK');

prompt === длительность сбора по дням ===
select to_char(run_date, 'YYYY-MM-DD') day, table_name, action, num_rows, round(secs / 60, 1) minutes
  from monthly_stats_log
 where action like 'GATHER%' and status = 'OK'
 order by id desc fetch first 20 rows only;

prompt === STANDBY (BIS6): партиции с сегодняшнего дня и NUM_ROWS=0 — должно быть 0 строк ===
select table_name, partition_name, num_rows, last_analyzed
  from dba_tab_statistics
 where owner = 'BIS' and object_type = 'PARTITION'
   and table_name in ('CALLS_00_' || to_char(sysdate, 'MMYYYY'),
                      'CALLS_00_' || to_char(add_months(sysdate, 1), 'MMYYYY'))
   and partition_name >= 'CALLS_' || to_char(sysdate, 'YYYYMMDD')
   and nvl(num_rows, 0) = 0
 order by 1, 2;
