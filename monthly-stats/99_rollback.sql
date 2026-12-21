-- =====================================================================
-- 99_rollback.sql — под STATSMGR. Статистика BIS не меняется; для отката
-- статистики конкретной таблицы:
--   exec dbms_stats.restore_table_stats('BIS','CALLS_00_012027', systimestamp - interval '1' day, force => true)
-- Префы инкрементального режима:
--   exec dbms_stats.set_table_prefs('BIS','CALLS_00_012027','INCREMENTAL','FALSE')
-- =====================================================================
begin dbms_scheduler.drop_job('MONTHLY_STATS_DAILY', force => true);
exception when others then null; end;
/
drop package monthly_stats;
drop view monthly_stats_last_run;
drop table monthly_stats_log purge;
drop table monthly_stats_cfg purge;
drop sequence monthly_stats_run_seq;
