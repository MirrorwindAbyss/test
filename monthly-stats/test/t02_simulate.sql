-- =====================================================================
-- t02_simulate.sql — под STATSMGR. Прогоняет ночи 29.12.2026 – 03.01.2027
-- на тестовых таблицах (p_date подставляется, ждать Нового года не нужно)
-- и печатает PASS/FAIL по каждой ночи.
--
-- Перед каждой «ночью» d: день d-1 догружается до 2000 строк, сегодняшний — до 300.
-- Проверки после ночи (для обоих семейств):
--   A. прогон без ERROR (в т.ч. CHECK: нет NUM_ROWS=0 с сегодняшнего дня и
--      во всей таблице следующего месяца);
--   B. у вчерашней партиции настоящая статистика: NUM_ROWS = 2000;
--   C. у сегодняшней партиции копия вчерашней: NUM_ROWS = 2000 (а не 0 и не 300);
--   D. у локального индекса сегодняшней партиции NUM_ROWS > 0
--   E. у субпартиций вчерашней и сегодняшней партиций нет NUM_ROWS=0.
-- =====================================================================
set serveroutput on size unlimited
set linesize 200

declare
  type t_fam is record (prefix varchar2(30), partpfx varchar2(10));
  type t_fams is table of t_fam;
  fams  t_fams := t_fams(t_fam('TST_CALLS_00_', 'CALLS_'), t_fam('TST_PCALLS_00_', 'P_'));
  fails number := 0;

  function prow(p_tab varchar2, p_part varchar2) return number is
    n number;
  begin
    select num_rows into n from dba_tab_partitions
     where table_owner = 'BIS_TST' and table_name = p_tab and partition_name = p_part;
    return n;
  end;
  function irow(p_tab varchar2, p_part varchar2) return number is
    n number;
  begin
    select ip.num_rows into n
      from dba_ind_partitions ip
      join dba_tab_partitions tp
        on tp.table_owner = 'BIS_TST' and tp.table_name = p_tab and tp.partition_name = p_part
     where ip.index_owner = 'BIS_TST' and ip.index_name = p_tab || '_SUBS_I'
       and ip.partition_position = tp.partition_position;
    return n;
  end;
  function zsub(p_tab varchar2, p_part varchar2) return number is
    n number;
  begin
    select count(*) into n from dba_tab_subpartitions
     where table_owner = 'BIS_TST' and table_name = p_tab and partition_name = p_part
       and nvl(num_rows, 0) = 0;
    return n;
  end;
  procedure chk(p_ok boolean, p_msg varchar2) is
  begin
    dbms_output.put_line(case when p_ok then '  PASS  ' else '  FAIL  ' end || p_msg);
    if not p_ok then fails := fails + 1; end if;
  end;
begin
  -- 0. dry-run ничего не меняет
  declare
    before number; after number;
  begin
    select sum(nvl(num_rows,0)) into before from dba_tab_partitions
     where table_owner = 'BIS_TST' and table_name like 'TST_%012027';
    begin
      monthly_stats.run_daily(p_date => date '2026-12-29' + 2/24, p_dry_run => true, p_owner => 'BIS_TST');
    exception when others then null;   -- в dry-run CHECK пишет WARN, ошибок быть не должно
    end;
    select sum(nvl(num_rows,0)) into after from dba_tab_partitions
     where table_owner = 'BIS_TST' and table_name like 'TST_%012027';
    dbms_output.put_line('dry-run, run_id=' || monthly_stats.last_run_id);
    chk(before = after, 'dry-run не изменил статистику январских таблиц (' || before || ' = ' || after || ')');
  end;

  for k in 0 .. 5 loop
    declare
      d     date := date '2026-12-29' + k;
      err   varchar2(4000);
      nerr  number;
    begin
      for i in 1 .. fams.count loop
        bis_tst.load_to(fams(i).prefix, d - 1, 2000);
        bis_tst.load_to(fams(i).prefix, d, 300);
      end loop;

      begin
        monthly_stats.run_daily(p_date => d + 2/24, p_owner => 'BIS_TST');
      exception when others then
        err := sqlerrm;
      end;

      dbms_output.put_line('=== ночь ' || to_char(d, 'YYYY-MM-DD') || ', run_id=' || monthly_stats.last_run_id);
      select count(*) into nerr from monthly_stats_log
       where run_id = monthly_stats.last_run_id and status = 'ERROR';
      chk(nerr = 0 and err is null, 'A. прогон без ошибок' || case when err is not null then ': ' || err end);

      for i in 1 .. fams.count loop
        declare
          ty varchar2(128) := fams(i).prefix || to_char(d - 1, 'MMYYYY');
          tt varchar2(128) := fams(i).prefix || to_char(d, 'MMYYYY');
          py varchar2(128) := fams(i).partpfx || to_char(d - 1, 'YYYYMMDD');
          pt varchar2(128) := fams(i).partpfx || to_char(d, 'YYYYMMDD');
          ry number := prow(ty, py);
          rt number := prow(tt, pt);
          it number := irow(tt, pt);
        begin
          chk(ry = 2000, 'B. ' || ty || '.' || py || ' (вчера) NUM_ROWS=' || ry);
          chk(rt = 2000, 'C. ' || tt || '.' || pt || ' (сегодня) NUM_ROWS=' || rt);
          chk(it > 0,    'D. индекс ' || tt || '_SUBS_I на сегодня NUM_ROWS=' || it);
          chk(zsub(ty, py) + zsub(tt, pt) = 0,
              'E. нулевых субпартиций вчера/сегодня: ' || (zsub(ty, py) + zsub(tt, pt)));
        end;
      end loop;
    end;
  end loop;

  dbms_output.put_line(case when fails = 0 then 'ИТОГ: все проверки PASS'
                            else 'ИТОГ: FAIL = ' || fails end);
end;
/
