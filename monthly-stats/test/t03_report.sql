-- =====================================================================
-- t03_report.sql — под STATSMGR. Что делал пакет и что получилось.
-- =====================================================================
set linesize 250 pagesize 200
col table_name format a24
col partition_name format a16
col action format a20
col status format a6
col message format a90 trunc

prompt === журнал тестовых прогонов (без построчных COPY OK) ===
select run_id, to_char(run_date,'YYYY-MM-DD') run_date, dry_run, table_name, partition_name,
       action, status, num_rows, secs, message
  from monthly_stats_log
 where (owner = 'BIS_TST' or owner is null)
   and not (action = 'COPY' and status in ('OK','DRYRUN'))
 order by id;

prompt === COPY по прогонам ===
select run_id, table_name, status, count(*) partitions
  from monthly_stats_log where action = 'COPY' and owner = 'BIS_TST'
 group by run_id, table_name, status order by run_id, table_name;

prompt === январь: префы и партиции с NUM_ROWS=0 ===
select t.table_name,
       dbms_stats.get_prefs('INCREMENTAL', t.owner, t.table_name) incremental,
       (select count(*) from dba_tab_partitions p where p.table_owner = t.owner
           and p.table_name = t.table_name and nvl(p.num_rows,0) = 0) zero_parts,
       (select count(*) from dba_tab_subpartitions s where s.table_owner = t.owner
           and s.table_name = t.table_name and nvl(s.num_rows,0) = 0) zero_subparts,
       (select num_rows from dba_tab_statistics g where g.owner = t.owner
           and g.table_name = t.table_name and g.object_type = 'TABLE') global_rows
  from dba_tables t
 where t.owner = 'BIS_TST' order by t.table_name;
