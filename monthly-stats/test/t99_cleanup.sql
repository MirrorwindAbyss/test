-- t99_cleanup.sql — под DBA: убрать тестовый стенд
delete from statsmgr.monthly_stats_cfg where owner = 'BIS_TST';
delete from statsmgr.monthly_stats_log where owner = 'BIS_TST';
commit;
drop user bis_tst cascade;
