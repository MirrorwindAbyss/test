-- =====================================================================
-- t01_setup.sql — под DBA. ТЕСТОВЫЙ стенд в отдельной схеме BIS_TST
-- (данные BIS не трогаются). Можно выполнять и на primary: таблицы крошечные.
--
-- Две помесячные «копии» структуры CALLS_00_MMYYYY:
--   TST_CALLS_00_MMYYYY  — партиции CALLS_YYYYMMDD, режим INCREMENTAL
--   TST_PCALLS_00_MMYYYY — партиции P_YYYYMMDD,     режим PARTITION
-- Каждая: range по дням, 4 хэш-субпартиции по SUBS_SUBS_ID, локальный индекс
-- <таблица>_SUBS_I, будущие партиции NUM_ROWS=0, статистика заблокирована.
-- Таблицы: декабрь 2026 и январь 2027.
-- =====================================================================
whenever sqlerror exit failure
set serveroutput on

declare
  n number;
begin
  select count(*) into n from dba_users where username = 'BIS_TST';
  if n > 0 then
    execute immediate 'drop user bis_tst cascade';
  end if;
  execute immediate 'create user bis_tst no authentication default tablespace users quota unlimited on users';
end;
/
grant create table, create procedure to bis_tst;

create or replace procedure bis_tst.create_month(p_prefix varchar2, p_partpfx varchar2, p_month date) as
  m   date := trunc(p_month, 'MM');
  tab varchar2(128) := p_prefix || to_char(m, 'MMYYYY');
  s   varchar2(32767);
begin
  s := 'create table ' || tab || ' (call_date date not null, subs_subs_id number not null,'
    || ' dur number, filler varchar2(60))'
    || ' partition by range (call_date) subpartition by hash (subs_subs_id) subpartitions 4 (';
  for d in 0 .. last_day(m) - m loop
    s := s || case when d > 0 then ',' end
           || 'partition ' || p_partpfx || to_char(m + d, 'YYYYMMDD')
           || ' values less than (date ''' || to_char(m + d + 1, 'YYYY-MM-DD') || ''')';
  end loop;
  execute immediate s || ')';
  execute immediate 'create index ' || tab || '_SUBS_I on ' || tab || '(subs_subs_id) local';
  dbms_stats.gather_table_stats('BIS_TST', tab);     -- пустая таблица: NUM_ROWS = 0 везде
  dbms_stats.lock_table_stats('BIS_TST', tab);     -- как в BIS: stattype_locked = ALL
end;
/

-- Догрузить день до p_rows строк.
create or replace procedure bis_tst.load_to(p_prefix varchar2, p_day date, p_rows number) as
  tab varchar2(128) := p_prefix || to_char(p_day, 'MMYYYY');
  n   number;
  k   number;
begin
  execute immediate 'select count(*) from ' || tab || ' where call_date >= :1 and call_date < :2'
    into n using trunc(p_day), trunc(p_day) + 1;
  k := p_rows - n;
  if k > 0 then
    execute immediate 'insert into ' || tab
      || ' select :d + (:n0 + level) / (:t + 1), trunc(dbms_random.value(1, 501)), level, rpad(''x'', 50, ''x'')'
      || '   from dual connect by level <= :k'
      using trunc(p_day), n, p_rows, k;
    commit;
  end if;
end;
/

begin
  for f in (select 'TST_CALLS_00_' p, 'CALLS_' pp from dual
            union all select 'TST_PCALLS_00_', 'P_' from dual) loop
    bis_tst.create_month(f.p, f.pp, date '2026-12-01');
    bis_tst.create_month(f.p, f.pp, date '2027-01-01');

    -- декабрь: 1–28 загружены полностью (2000 строк), 29-е частично (300)
    for d in 0 .. 27 loop
      bis_tst.load_to(f.p, date '2026-12-01' + d, 2000);
    end loop;
    bis_tst.load_to(f.p, date '2026-12-29', 300);

    -- «как сейчас в BIS»: у 1–27 есть статистика, 28-е и дальше — 0
    for d in 0 .. 26 loop
      dbms_stats.gather_table_stats('BIS_TST', f.p || '122026',
          partname => f.pp || to_char(date '2026-12-01' + d, 'YYYYMMDD'),
          granularity => 'PARTITION', force => true);
    end loop;
  end loop;
end;
/

grant execute on bis_tst.load_to to statsmgr;

-- тестовые семейства (под STATSMGR-таблицу настроек)
delete from statsmgr.monthly_stats_cfg where owner = 'BIS_TST';
insert into statsmgr.monthly_stats_cfg(owner, table_prefix, enabled, gather_mode, estimate_pct, degree, gather_local_idx)
values ('BIS_TST', 'TST_CALLS_00_',  'Y', 'INCREMENTAL', null, 1, 'Y');
insert into statsmgr.monthly_stats_cfg(owner, table_prefix, enabled, gather_mode, estimate_pct, degree, gather_local_idx)
values ('BIS_TST', 'TST_PCALLS_00_', 'Y', 'PARTITION',   null, 1, 'Y');
commit;

prompt t01_setup: OK
