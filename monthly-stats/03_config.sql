-- =====================================================================
-- 03_config.sql — под STATSMGR. Какие помесячные семейства обслуживать.
--
-- CALLS_00_: режим INCREMENTAL. Текущая таблица CALLS_00_122026 не готовилась
-- заранее, поэтому до конца декабря она собирается как PARTITION (одна
-- вчерашняя партиция). CALLS_00_012027 будет переведена в INCREMENTAL первым же
-- прогоном, если она уже создана, и с 2 января пойдёт инкрементальный сбор.
--
-- Чтобы отказаться от инкрементального режима, оставив копирование:
--   update monthly_stats_cfg set gather_mode='PARTITION' where table_prefix='CALLS_00_';
-- (prefs уже подготовленной таблицы тогда снимаются вручную:
--   exec dbms_stats.set_table_prefs('BIS','CALLS_00_012027','INCREMENTAL','FALSE'))
-- =====================================================================
insert into monthly_stats_cfg(owner, table_prefix, enabled, gather_mode, estimate_pct, degree, gather_local_idx)
values ('BIS', 'CALLS_00_', 'Y', 'INCREMENTAL', null, 8, 'Y');

-- Остальные семейства — после проверки на CALLS:
-- insert into monthly_stats_cfg values ('BIS','BBA_CALLS_00_', 'Y','INCREMENTAL',null,8,'Y');
-- insert into monthly_stats_cfg values ('BIS','CALL_PARTS_00_','Y','INCREMENTAL',null,8,'Y');
-- insert into monthly_stats_cfg values ('BIS','PSTN_CALLS_00_','Y','PARTITION',  null,4,'Y');
commit;
