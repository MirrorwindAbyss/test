-- =====================================================================
-- 06_dry_run_bis.sql — под STATSMGR на PRIMARY. Ничего не меняет:
-- пакет только пишет в журнал, что сделал бы. Три «ночи»: сегодня,
-- 1 января (переход месяца) и 2 января (первый инкрементальный сбор).
-- Важно: в dry-run подготовка января не записывается как выполненная,
-- поэтому «2 января» покажет GATHER_PARTITION — в боевом прогоне будет INCREMENTAL.
-- =====================================================================
set linesize 220 pagesize 300
col table_name format a20
col partition_name format a16
col action format a20
col status format a6
col message format a80 trunc

begin
  for d in (select sysdate dt from dual
            union all select date '2027-01-01' + 2/24 from dual
            union all select date '2027-01-02' + 2/24 from dual) loop
    begin
      monthly_stats.run_daily(p_date => d.dt, p_dry_run => true, p_owner => 'BIS', p_prefix => 'CALLS_00_');
    exception when others then
      dbms_output.put_line(sqlerrm);
    end;
  end loop;
end;
/

select run_id, to_char(run_date, 'YYYY-MM-DD') run_date, table_name, partition_name, action, status, num_rows, message
  from monthly_stats_log
 where run_id > (select max(run_id) - 3 from monthly_stats_log)
   and not (action = 'COPY' and status = 'DRYRUN')
 order by id;

prompt === сколько партиций скопировал бы каждый прогон ===
select run_id, table_name, count(*) partitions
  from monthly_stats_log
 where run_id > (select max(run_id) - 3 from monthly_stats_log) and action = 'COPY'
 group by run_id, table_name order by 1, 2;
