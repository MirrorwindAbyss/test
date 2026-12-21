-- =====================================================================
-- 04_job.sql — под STATSMGR. Создаётся ВЫКЛЮЧЕННЫМ: включить после тестов.
-- 02:00 — вчерашний день уже загружен. Сегодняшняя партиция к полуночи уже
-- имеет копию с прошлой ночи (копируются все будущие дни), так что окна
-- 00:00–02:00 с нулями нет.
-- =====================================================================
begin
  begin dbms_scheduler.drop_job('MONTHLY_STATS_DAILY', force => true);
  exception when others then null; end;

  dbms_scheduler.create_job(
    job_name        => 'MONTHLY_STATS_DAILY',
    job_type        => 'PLSQL_BLOCK',
    job_action      => 'begin monthly_stats.run_daily; end;',
    -- start_date задаёт часовой пояс расписания; укажите пояс сервера БД, если он не совпадает с сессией
    start_date      => trunc(systimestamp) + interval '1' day + interval '2' hour,
    repeat_interval => 'FREQ=DAILY;BYHOUR=2;BYMINUTE=0;BYSECOND=0',
    enabled         => false,
    comments        => 'Статистика помесячных таблиц: сбор вчера, копия на сегодня/будущее, подготовка следующего месяца');
end;
/

-- Включение (после тестов) и отключение старого задания:
--   exec dbms_scheduler.enable('STATSMGR.MONTHLY_STATS_DAILY')
--   exec dbms_scheduler.disable('<владелец>.COPY_CALLS_PART_STATS')
