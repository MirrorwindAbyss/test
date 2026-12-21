-- =====================================================================
-- 02_monthly_stats_pkg.sql — под STATSMGR.
--
-- Ночное обслуживание статистики помесячных таблиц с дневными партициями
-- (CALLS_00_MMYYYY и т.п.). Один прогон, по каждому семейству из MONTHLY_STATS_CFG:
--
--   1. GATHER   — настоящая статистика вчерашней партиции (в таблице вчерашнего
--                 месяца: 1-го числа это последняя партиция прошлого месяца).
--                 INCREMENTAL-таблица: gather по всей таблице, granularity AUTO
--                 (читается только изменённое + партиции без синопсисов).
--                 Остальные: только вчерашняя партиция, granularity PARTITION.
--                 Плюс партиции локальных индексов за вчера.
--   2. COPY     — статистика вчерашней партиции копируется на СЕГОДНЯ и ВСЕ будущие
--                 партиции текущего месяца (перезаписывается каждую ночь, так что
--                 и копия, и «пустой сбор» инкрементального режима затираются).
--                 Внутри одной таблицы — COPY_TABLE_STATS. Между таблицами
--                 (1-е число) — SET_*_STATS: партиция, столбцы (NDV/плотность/NULL,
--                 без min/max и гистограмм), субпартиции, локальные индексы.
--   3. NEXT     — таблица следующего месяца, если уже создана: для INCREMENTAL —
--                 выставляются prefs до начала месяца; партиции с NUM_ROWS=0
--                 заполняются копией. К 1-му числу всё уже приехало на standby.
--   4. CHECK    — у сегодняшней и будущих партиций текущего месяца и у всех
--                 партиций следующего не должно быть NUM_ROWS=0. Иначе ERROR.
--
-- Любой ERROR в журнале => в конце raise_application_error, задание scheduler
-- получает статус FAILED. Ошибка одного шага не отменяет следующие
-- (не собралась вчерашняя партиция — копирование всё равно выполняется).
--
-- Статистика заблокирована (stattype_locked=ALL) — везде force=>true, блокировку
-- пакет не трогает.
--
-- День партиции определяется по HIGH_VALUE (VALUES LESS THAN <день+1>), а не по
-- имени, поэтому семейства с другими именами партиций работают так же.
-- =====================================================================
create or replace package monthly_stats authid definer as

  -- Основная точка входа для задания.
  --   p_date    — «текущий момент»; null = sysdate. Для теста можно подставить
  --               любую дату, например date'2027-01-01' + 2/24.
  --   p_dry_run — true: ничего не менять, только записать в журнал, что было бы сделано.
  --   p_owner / p_prefix — ограничить одним семейством.
  procedure run_daily(p_date    date     default null,
                      p_dry_run boolean  default false,
                      p_owner   varchar2 default null,
                      p_prefix  varchar2 default null);

  -- Последний run_id (после run_daily в той же сессии).
  function last_run_id return number;

  -- Вывести через dbms_output состояние партиций семейства на дату (для ручной проверки).
  procedure show(p_owner varchar2, p_prefix varchar2, p_date date default null);

end monthly_stats;
/

create or replace package body monthly_stats as

  g_run_id   number;
  g_run_date date;
  g_dry      boolean := false;
  g_errors   pls_integer := 0;

  type t_part  is record (name varchar2(128), pos number, day date,
                          num_rows number, last_analyzed date);
  type t_parts is table of t_part index by pls_integer;

  ---------------------------------------------------------------------------
  -- журнал
  ---------------------------------------------------------------------------
  procedure log(p_action varchar2, p_status varchar2,
                p_owner varchar2 default null, p_table varchar2 default null,
                p_part varchar2 default null, p_rows number default null,
                p_secs number default null, p_msg varchar2 default null) is
    pragma autonomous_transaction;
  begin
    insert into monthly_stats_log(run_id, run_date, dry_run, owner, table_name,
                                  partition_name, action, status, num_rows, secs, message)
    values (g_run_id, g_run_date, case when g_dry then 'Y' else 'N' end,
            p_owner, p_table, p_part, p_action, p_status, p_rows,
            round(p_secs, 1), substr(p_msg, 1, 4000));
    commit;
    if p_status = 'ERROR' then
      g_errors := g_errors + 1;
    end if;
  end log;

  function secs_since(p_t0 number) return number is
  begin
    return (dbms_utility.get_time - p_t0) / 100;
  end;

  function err_text return varchar2 is
  begin
    return substr(sqlerrm || ' | ' || dbms_utility.format_error_backtrace, 1, 4000);
  end;

  function last_run_id return number is
  begin
    return g_run_id;
  end;

  ---------------------------------------------------------------------------
  -- словарь
  ---------------------------------------------------------------------------
  function table_exists(p_owner varchar2, p_table varchar2) return boolean is
    n number;
  begin
    select count(*) into n from dba_tables
     where owner = p_owner and table_name = p_table;
    return n > 0;
  end;

  -- Дневные партиции таблицы: день = HIGH_VALUE - 1.
  function get_parts(p_owner varchar2, p_table varchar2) return t_parts is
    l  t_parts;
    i  pls_integer := 0;
    hv varchar2(32767);
    d  date;
  begin
    for r in (select partition_name, partition_position, high_value,
                     num_rows, last_analyzed
                from dba_tab_partitions
               where table_owner = p_owner and table_name = p_table
               order by partition_position) loop
      hv := r.high_value;
      continue when hv is null or upper(hv) like '%MAXVALUE%';
      execute immediate 'select cast(' || hv || ' as date) from dual' into d;
      i := i + 1;
      l(i).name          := r.partition_name;
      l(i).pos           := r.partition_position;
      l(i).day           := trunc(d) - 1;
      l(i).num_rows      := r.num_rows;
      l(i).last_analyzed := r.last_analyzed;
    end loop;
    return l;
  end get_parts;

  function find_day(p_parts t_parts, p_day date) return pls_integer is
  begin
    for i in 1 .. p_parts.count loop
      if p_parts(i).day = trunc(p_day) then
        return i;
      end if;
    end loop;
    return null;
  end;

  -- Имя партиции локального индекса на той же позиции, что и партиция таблицы.
  function ind_part_name(p_owner varchar2, p_index varchar2, p_pos number) return varchar2 is
    n varchar2(128);
  begin
    select partition_name into n from dba_ind_partitions
     where index_owner = p_owner and index_name = p_index and partition_position = p_pos;
    return n;
  exception when no_data_found then
    return null;
  end;

  function incremental_ready(p_owner varchar2, p_table varchar2) return boolean is
    n number;
  begin
    if upper(dbms_stats.get_prefs('INCREMENTAL', p_owner, p_table)) <> 'TRUE' then
      return false;
    end if;
    -- Только таблицы, которые МЫ перевели в INCREMENTAL до начала их месяца:
    -- иначе первый инкрементальный сбор прочитает всю таблицу (13+ ТБ).
    select count(*) into n from monthly_stats_log
     where owner = p_owner and table_name = p_table
       and action = 'PREPARE_INCREMENTAL' and status = 'OK';
    return n > 0;
  end;

  ---------------------------------------------------------------------------
  -- субпартиции: NUM_ROWS=0 -> доля партиции (таблица и локальные индексы)
  ---------------------------------------------------------------------------
  procedure fix_subparts(p_owner varchar2, p_table varchar2, p_part varchar2,
                         p_pos number, p_only_zero boolean) is
    pr number; pb number; pl number; cnt number;
  begin
    if g_dry then return; end if;

    select num_rows, blocks, avg_row_len into pr, pb, pl
      from dba_tab_partitions
     where table_owner = p_owner and table_name = p_table and partition_name = p_part;
    select count(*) into cnt from dba_tab_subpartitions
     where table_owner = p_owner and table_name = p_table and partition_name = p_part;
    if cnt = 0 or nvl(pr, 0) = 0 then
      return;
    end if;

    for s in (select subpartition_name, num_rows from dba_tab_subpartitions
               where table_owner = p_owner and table_name = p_table
                 and partition_name = p_part) loop
      if not p_only_zero or nvl(s.num_rows, 0) = 0 then
        dbms_stats.set_table_stats(p_owner, p_table, partname => s.subpartition_name,
            numrows => ceil(pr / cnt), numblks => ceil(nvl(pb, 0) / cnt),
            avgrlen => pl, force => true, no_invalidate => false);
      end if;
    end loop;

    for i in (select index_name from dba_part_indexes
               where owner = p_owner and table_name = p_table and locality = 'LOCAL') loop
      declare
        ip varchar2(128) := ind_part_name(p_owner, i.index_name, p_pos);
        r  dba_ind_partitions%rowtype;
        ic number;
      begin
        if ip is not null then
          select * into r from dba_ind_partitions
           where index_owner = p_owner and index_name = i.index_name and partition_name = ip;
          select count(*) into ic from dba_ind_subpartitions
           where index_owner = p_owner and index_name = i.index_name and partition_name = ip;
          if ic > 0 and nvl(r.num_rows, 0) > 0 then
            for s in (select subpartition_name, num_rows from dba_ind_subpartitions
                       where index_owner = p_owner and index_name = i.index_name
                         and partition_name = ip) loop
              if not p_only_zero or nvl(s.num_rows, 0) = 0 then
                dbms_stats.set_index_stats(p_owner, i.index_name, partname => s.subpartition_name,
                    numrows  => ceil(r.num_rows / ic),
                    numlblks => ceil(nvl(r.leaf_blocks, 0) / ic),
                    numdist  => ceil(nvl(r.distinct_keys, 0) / ic),
                    avglblk  => r.avg_leaf_blocks_per_key,
                    avgdblk  => r.avg_data_blocks_per_key,
                    clstfct  => ceil(nvl(r.clustering_factor, 0) / ic),
                    indlevel => r.blevel,
                    force => true, no_invalidate => false);
              end if;
            end loop;
          end if;
        end if;
      end;
    end loop;
  end fix_subparts;

  ---------------------------------------------------------------------------
  -- копия между РАЗНЫМИ таблицами (COPY_TABLE_STATS так не умеет)
  ---------------------------------------------------------------------------
  procedure copy_cross(p_owner varchar2, p_src_tab varchar2, p_src_part varchar2,
                       p_src_pos number, p_dst_tab varchar2, p_dst_part varchar2,
                       p_dst_pos number) is
    pr number; pb number; pl number;
  begin
    select num_rows, blocks, avg_row_len into pr, pb, pl
      from dba_tab_partitions
     where table_owner = p_owner and table_name = p_src_tab and partition_name = p_src_part;

    -- 1. партиция таблицы
    dbms_stats.set_table_stats(p_owner, p_dst_tab, partname => p_dst_part,
        numrows => pr, numblks => pb, avgrlen => pl, force => true, no_invalidate => false);

    -- 2. столбцы: NDV, плотность, NULL, средняя длина. Без min/max и гистограмм:
    --    min/max прошлого месяца дали бы «выход за диапазон» по датам.
    --    Ключ партиционирования пропускаем.
    for c in (select s.column_name, s.num_distinct, s.density, s.num_nulls, s.avg_col_len
                from dba_part_col_statistics s
               where s.owner = p_owner and s.table_name = p_src_tab
                 and s.partition_name = p_src_part and s.num_distinct is not null
                 and s.column_name not in (select k.column_name from dba_part_key_columns k
                                            where k.owner = p_owner and k.name = p_src_tab
                                              and k.object_type = 'TABLE')
                 and s.column_name in (select t.column_name from dba_tab_columns t
                                        where t.owner = p_owner and t.table_name = p_dst_tab)) loop
      dbms_stats.set_column_stats(p_owner, p_dst_tab, c.column_name, partname => p_dst_part,
          distcnt => c.num_distinct, density => c.density, nullcnt => c.num_nulls,
          avgclen => c.avg_col_len, force => true, no_invalidate => false);
    end loop;

    -- 3. партиции локальных индексов: индекс источника ищем по имени с заменой
    --    имени таблицы (CALLS_00_012027_SUBS_I <- CALLS_00_122026_SUBS_I)
    for i in (select index_name from dba_part_indexes
               where owner = p_owner and table_name = p_dst_tab and locality = 'LOCAL') loop
      declare
        src_idx varchar2(128) := replace(i.index_name, p_dst_tab, p_src_tab);
        sip     varchar2(128) := ind_part_name(p_owner, src_idx, p_src_pos);
        dip     varchar2(128) := ind_part_name(p_owner, i.index_name, p_dst_pos);
        r       dba_ind_partitions%rowtype;
      begin
        if sip is null or dip is null then
          log('COPY_INDEX', 'WARN', p_owner, i.index_name, dip,
              p_msg => 'нет парного индекса/партиции ' || src_idx || ' в ' || p_src_tab
                       || ': статистика индекса не скопирована');
        else
          select * into r from dba_ind_partitions
           where index_owner = p_owner and index_name = src_idx and partition_name = sip;
          if r.num_rows is null then
            log('COPY_INDEX', 'WARN', p_owner, i.index_name, dip,
                p_msg => 'у ' || src_idx || '.' || sip || ' нет статистики');
          else
            dbms_stats.set_index_stats(p_owner, i.index_name, partname => dip,
                numrows => r.num_rows, numlblks => r.leaf_blocks, numdist => r.distinct_keys,
                avglblk => r.avg_leaf_blocks_per_key, avgdblk => r.avg_data_blocks_per_key,
                clstfct => r.clustering_factor, indlevel => r.blevel,
                force => true, no_invalidate => false);
          end if;
        end if;
      end;
    end loop;

    -- 4. субпартиции таблицы и индексов — доля партиции
    fix_subparts(p_owner, p_dst_tab, p_dst_part, p_dst_pos, p_only_zero => false);
  end copy_cross;

  ---------------------------------------------------------------------------
  -- копия одной партиции (в той же таблице или между таблицами)
  ---------------------------------------------------------------------------
  procedure copy_one(p_owner varchar2, p_src_tab varchar2, p_src t_part,
                     p_dst_tab varchar2, p_dst t_part) is
    t0 number := dbms_utility.get_time;
  begin
    if g_dry then
      log('COPY', 'DRYRUN', p_owner, p_dst_tab, p_dst.name, p_src.num_rows,
          p_msg => 'из ' || p_src_tab || '.' || p_src.name);
      return;
    end if;

    if p_src_tab = p_dst_tab then
      dbms_stats.copy_table_stats(p_owner, p_dst_tab, srcpartname => p_src.name,
                                  dstpartname => p_dst.name, force => true);
      fix_subparts(p_owner, p_dst_tab, p_dst.name, p_dst.pos, p_only_zero => true);
    else
      copy_cross(p_owner, p_src_tab, p_src.name, p_src.pos, p_dst_tab, p_dst.name, p_dst.pos);
    end if;

    log('COPY', 'OK', p_owner, p_dst_tab, p_dst.name, p_src.num_rows, secs_since(t0),
        'из ' || p_src_tab || '.' || p_src.name);
  exception when others then
    log('COPY', 'ERROR', p_owner, p_dst_tab, p_dst.name, p_msg => err_text);
  end copy_one;

  -- Копировать p_src на партиции p_dst_tab с днём >= p_from_day.
  procedure copy_range(p_owner varchar2, p_src_tab varchar2, p_src t_part,
                       p_dst_tab varchar2, p_from_day date, p_only_zero boolean) is
    parts t_parts := get_parts(p_owner, p_dst_tab);
  begin
    for i in 1 .. parts.count loop
      if parts(i).day >= p_from_day
         and not (p_src_tab = p_dst_tab and parts(i).name = p_src.name)
         and (not p_only_zero or nvl(parts(i).num_rows, 0) = 0) then
        copy_one(p_owner, p_src_tab, p_src, p_dst_tab, parts(i));
      end if;
    end loop;
  end copy_range;

  -- Общая статистика таблицы: если 0/null — сумма по партициям.
  procedure ensure_global(p_owner varchar2, p_table varchar2) is
    g number; sr number; sb number; al number;
  begin
    select max(num_rows) into g from dba_tab_statistics
     where owner = p_owner and table_name = p_table and object_type = 'TABLE';
    if nvl(g, 0) > 0 then
      return;
    end if;
    select sum(num_rows), sum(blocks), max(avg_row_len) into sr, sb, al
      from dba_tab_partitions
     where table_owner = p_owner and table_name = p_table;
    if nvl(sr, 0) = 0 then
      return;
    end if;
    if g_dry then
      log('SET_GLOBAL', 'DRYRUN', p_owner, p_table, null, sr);
      return;
    end if;
    dbms_stats.set_table_stats(p_owner, p_table, numrows => sr, numblks => sb,
                               avgrlen => al, force => true, no_invalidate => false);
    log('SET_GLOBAL', 'OK', p_owner, p_table, null, sr, p_msg => 'сумма по партициям');
  exception when others then
    log('SET_GLOBAL', 'ERROR', p_owner, p_table, p_msg => err_text);
  end ensure_global;

  ---------------------------------------------------------------------------
  -- 1. сбор вчерашней партиции
  ---------------------------------------------------------------------------
  procedure gather_day(f monthly_stats_cfg%rowtype, p_table varchar2, p_day date) is
    parts t_parts;
    k     pls_integer;
    t0    number;
    incr  boolean;
    n     number;
  begin
    if not table_exists(f.owner, p_table) then
      log('GATHER', 'ERROR', f.owner, p_table, p_msg => 'нет таблицы за вчера');
      return;
    end if;
    parts := get_parts(f.owner, p_table);
    k := find_day(parts, p_day);
    if k is null then
      log('GATHER', 'ERROR', f.owner, p_table,
          p_msg => 'нет партиции за ' || to_char(p_day, 'YYYY-MM-DD'));
      return;
    end if;
    if parts(k).last_analyzed >= trunc(g_run_date) then
      log('GATHER', 'SKIP', f.owner, p_table, parts(k).name, parts(k).num_rows,
          p_msg => 'уже собрана сегодня: ' || to_char(parts(k).last_analyzed, 'YYYY-MM-DD HH24:MI'));
      return;
    end if;

    incr := f.gather_mode = 'INCREMENTAL' and incremental_ready(f.owner, p_table);

    if g_dry then
      log(case when incr then 'GATHER_INCREMENTAL' else 'GATHER_PARTITION' end, 'DRYRUN',
          f.owner, p_table, parts(k).name, parts(k).num_rows,
          p_msg => 'degree=' || f.degree || ' estimate=' || nvl(to_char(f.estimate_pct), 'AUTO'));
      return;
    end if;

    t0 := dbms_utility.get_time;
    begin
      if incr then
        dbms_stats.flush_database_monitoring_info;
        dbms_stats.gather_table_stats(f.owner, p_table,
            granularity => 'AUTO', cascade => false, degree => f.degree,
            force => true, no_invalidate => false);
      else
        dbms_stats.gather_table_stats(f.owner, p_table, partname => parts(k).name,
            granularity => 'PARTITION',
            estimate_percent => nvl(f.estimate_pct, dbms_stats.auto_sample_size),
            cascade => false, degree => f.degree, force => true, no_invalidate => false);
      end if;
      if not incr then
        -- granularity PARTITION не трогает субпартиции: им — доля партиции
        fix_subparts(f.owner, p_table, parts(k).name, parts(k).pos, p_only_zero => false);
      end if;
      select num_rows into n from dba_tab_partitions
       where table_owner = f.owner and table_name = p_table and partition_name = parts(k).name;
      log(case when incr then 'GATHER_INCREMENTAL' else 'GATHER_PARTITION' end, 'OK',
          f.owner, p_table, parts(k).name, n, secs_since(t0));
    exception when others then
      log(case when incr then 'GATHER_INCREMENTAL' else 'GATHER_PARTITION' end, 'ERROR',
          f.owner, p_table, parts(k).name, p_secs => secs_since(t0), p_msg => err_text);
      return;
    end;

    -- Диагностика для теста: сколько партиций с днём >= сегодня стало 0 после сбора.
    -- В инкрементальном режиме это ожидаемо (пустые партиции без синопсисов
    -- собираются в 0), их перезапишет шаг COPY.
    if incr then
      parts := get_parts(f.owner, p_table);
      n := 0;
      for i in 1 .. parts.count loop
        if parts(i).day >= trunc(g_run_date) and nvl(parts(i).num_rows, 0) = 0 then
          n := n + 1;
        end if;
      end loop;
      log('AFTER_GATHER', 'INFO', f.owner, p_table, null, n,
          p_msg => 'партиций с днём >= сегодня и NUM_ROWS=0 сразу после сбора (до COPY)');
    end if;

    -- партиции локальных индексов за вчера
    if f.gather_local_idx = 'Y' then
      for i in (select index_name from dba_part_indexes
                 where owner = f.owner and table_name = p_table and locality = 'LOCAL') loop
        declare
          ip varchar2(128) := ind_part_name(f.owner, i.index_name, parts(k).pos);
        begin
          t0 := dbms_utility.get_time;
          dbms_stats.gather_index_stats(f.owner, i.index_name, partname => ip,
              estimate_percent => nvl(f.estimate_pct, dbms_stats.auto_sample_size),
              degree => f.degree, granularity => 'PARTITION',
              force => true, no_invalidate => false);
          log('GATHER_INDEX', 'OK', f.owner, i.index_name, ip, p_secs => secs_since(t0));
        exception when others then
          log('GATHER_INDEX', 'ERROR', f.owner, i.index_name, ip, p_msg => err_text);
        end;
      end loop;
      -- субпартиции локальных индексов — по свежей статистике партиции индекса
      if not incr then
        fix_subparts(f.owner, p_table, parts(k).name, parts(k).pos, p_only_zero => false);
      end if;
    end if;
  end gather_day;

  ---------------------------------------------------------------------------
  -- источник: последняя партиция с NUM_ROWS>0 до сегодняшнего дня
  -- (сначала в таблице текущего месяца, потом в таблице вчерашнего)
  ---------------------------------------------------------------------------
  procedure find_source(p_owner varchar2, p_tab_today varchar2, p_tab_yday varchar2,
                        p_today date, o_tab out varchar2, o_part out t_part) is
    procedure scan(p_tab varchar2) is
      parts t_parts;
    begin
      if o_tab is not null or not table_exists(p_owner, p_tab) then
        return;
      end if;
      parts := get_parts(p_owner, p_tab);
      for i in reverse 1 .. parts.count loop
        if parts(i).day < p_today and nvl(parts(i).num_rows, 0) > 0 then
          o_tab  := p_tab;
          o_part := parts(i);
          return;
        end if;
      end loop;
    end;
  begin
    o_tab := null;
    scan(p_tab_today);
    scan(p_tab_yday);
  end find_source;

  ---------------------------------------------------------------------------
  -- 3. таблица следующего месяца
  ---------------------------------------------------------------------------
  procedure prepare_next(f monthly_stats_cfg%rowtype, p_next varchar2,
                         p_src_tab varchar2, p_src t_part) is
    first_day date := to_date(substr(p_next, length(f.table_prefix) + 1), 'MMYYYY');
  begin
    if not table_exists(f.owner, p_next) then
      log('NEXT_MONTH', 'INFO', f.owner, p_next, p_msg => 'таблица ещё не создана');
      return;
    end if;

    if f.gather_mode = 'INCREMENTAL' and g_run_date < first_day
       and not incremental_ready(f.owner, p_next) then
      if g_dry then
        log('PREPARE_INCREMENTAL', 'DRYRUN', f.owner, p_next);
      else
        begin
          dbms_stats.set_table_prefs(f.owner, p_next, 'INCREMENTAL', 'TRUE');
          dbms_stats.set_table_prefs(f.owner, p_next, 'ESTIMATE_PERCENT', 'DBMS_STATS.AUTO_SAMPLE_SIZE');
          dbms_stats.set_table_prefs(f.owner, p_next, 'GRANULARITY', 'AUTO');
          log('PREPARE_INCREMENTAL', 'OK', f.owner, p_next,
              p_msg => 'INCREMENTAL=TRUE, AUTO_SAMPLE_SIZE, GRANULARITY=AUTO');
        exception when others then
          log('PREPARE_INCREMENTAL', 'ERROR', f.owner, p_next, p_msg => err_text);
        end;
      end if;
    end if;

    if p_src_tab is not null then
      copy_range(f.owner, p_src_tab, p_src, p_next, first_day, p_only_zero => true);
      ensure_global(f.owner, p_next);
    end if;
  end prepare_next;

  ---------------------------------------------------------------------------
  -- 4. проверка: нулей быть не должно
  ---------------------------------------------------------------------------
  procedure check_zero(p_owner varchar2, p_table varchar2, p_from_day date) is
    parts t_parts;
    n     number := 0;
    names varchar2(4000);
  begin
    if not table_exists(p_owner, p_table) then
      return;
    end if;
    parts := get_parts(p_owner, p_table);
    for i in 1 .. parts.count loop
      if parts(i).day >= p_from_day and nvl(parts(i).num_rows, 0) = 0 then
        n := n + 1;
        names := substr(names || ' ' || parts(i).name, 1, 3900);
      end if;
    end loop;
    if n > 0 then
      log('CHECK', case when g_dry then 'WARN' else 'ERROR' end, p_owner, p_table, null, n,
          p_msg => 'партиции с NUM_ROWS=0:' || names);
    else
      log('CHECK', 'OK', p_owner, p_table, null, 0,
          p_msg => 'нет партиций с NUM_ROWS=0 начиная с ' || to_char(p_from_day, 'YYYY-MM-DD'));
    end if;
  end check_zero;

  ---------------------------------------------------------------------------
  procedure run_family(f monthly_stats_cfg%rowtype) is
    d0      date          := trunc(g_run_date);
    t_today varchar2(128) := f.table_prefix || to_char(d0, 'MMYYYY');
    t_yday  varchar2(128) := f.table_prefix || to_char(d0 - 1, 'MMYYYY');
    t_next  varchar2(128) := f.table_prefix || to_char(add_months(trunc(d0, 'MM'), 1), 'MMYYYY');
    src_tab varchar2(128);
    src     t_part;
  begin
    log('FAMILY', 'INFO', f.owner, f.table_prefix || '*', null, null, null,
        'mode=' || f.gather_mode || ' today=' || t_today || ' yday=' || t_yday || ' next=' || t_next);

    -- 1
    if f.gather_mode <> 'NONE' then
      begin
        gather_day(f, t_yday, d0 - 1);
      exception when others then
        log('GATHER', 'ERROR', f.owner, t_yday, p_msg => err_text);
      end;
    end if;

    -- 2
    find_source(f.owner, t_today, t_yday, d0, src_tab, src);
    -- dry-run: сбор не выполнялся, источником был бы вчерашний день
    if g_dry and f.gather_mode <> 'NONE' and table_exists(f.owner, t_yday)
       and (src_tab is null or src.day < d0 - 1) then
      declare
        parts t_parts := get_parts(f.owner, t_yday);
        k     pls_integer := find_day(parts, d0 - 1);
      begin
        if k is not null then
          src_tab := t_yday;
          src     := parts(k);
          log('SOURCE', 'DRYRUN', f.owner, src_tab, src.name, null,
              p_msg => 'источником станет вчерашняя партиция после сбора');
        end if;
      end;
    end if;
    if src_tab is null then
      log('SOURCE', 'ERROR', f.owner, t_today,
          p_msg => 'нет партиции-источника с NUM_ROWS>0 ни в ' || t_today || ', ни в ' || t_yday);
    else
      log('SOURCE', 'INFO', f.owner, src_tab, src.name, src.num_rows,
          p_msg => 'день ' || to_char(src.day, 'YYYY-MM-DD'));
      if src.day < d0 - 1 and not g_dry then
        log('SOURCE', 'WARN', f.owner, src_tab, src.name,
            p_msg => 'источник не вчерашний: у вчерашней партиции нет статистики');
      end if;
      if table_exists(f.owner, t_today) then
        copy_range(f.owner, src_tab, src, t_today, d0, p_only_zero => false);
        ensure_global(f.owner, t_today);
      else
        log('COPY', 'ERROR', f.owner, t_today, p_msg => 'нет таблицы текущего месяца');
      end if;
    end if;

    -- 3
    begin
      prepare_next(f, t_next, src_tab, src);
    exception when others then
      log('NEXT_MONTH', 'ERROR', f.owner, t_next, p_msg => err_text);
    end;

    -- 4
    if table_exists(f.owner, t_today) then
      check_zero(f.owner, t_today, d0);
    end if;
    if table_exists(f.owner, t_next) then
      check_zero(f.owner, t_next, add_months(trunc(d0, 'MM'), 1));
    end if;
  end run_family;

  ---------------------------------------------------------------------------
  procedure run_daily(p_date date default null, p_dry_run boolean default false,
                      p_owner varchar2 default null, p_prefix varchar2 default null) is
    t0 number := dbms_utility.get_time;
  begin
    g_run_id   := monthly_stats_run_seq.nextval;
    g_run_date := nvl(p_date, sysdate);
    g_dry      := nvl(p_dry_run, false);
    g_errors   := 0;

    log('RUN_START', 'INFO', p_msg => 'date=' || to_char(g_run_date, 'YYYY-MM-DD HH24:MI'));

    for f in (select * from monthly_stats_cfg
               where enabled = 'Y'
                 and (p_owner  is null or owner        = upper(p_owner))
                 and (p_prefix is null or table_prefix = upper(p_prefix))
               order by owner, table_prefix) loop
      begin
        run_family(f);
      exception when others then
        log('FAMILY', 'ERROR', f.owner, f.table_prefix || '*', p_msg => err_text);
      end;
    end loop;

    log('RUN_END', case when g_errors > 0 then 'WARN' else 'INFO' end,
        p_secs => secs_since(t0), p_msg => 'errors=' || g_errors);

    if g_errors > 0 then
      raise_application_error(-20100, 'monthly_stats: ошибок ' || g_errors
          || ', run_id=' || g_run_id || ' (см. MONTHLY_STATS_LOG)');
    end if;
  end run_daily;

  ---------------------------------------------------------------------------
  procedure show(p_owner varchar2, p_prefix varchar2, p_date date default null) is
    d0 date := trunc(nvl(p_date, sysdate));
    procedure one(p_tab varchar2) is
      parts t_parts;
    begin
      if not table_exists(upper(p_owner), p_tab) then
        dbms_output.put_line(p_tab || ': нет таблицы');
        return;
      end if;
      parts := get_parts(upper(p_owner), p_tab);
      dbms_output.put_line(p_tab || '  INCREMENTAL=' ||
                           dbms_stats.get_prefs('INCREMENTAL', upper(p_owner), p_tab));
      for i in 1 .. parts.count loop
        dbms_output.put_line('  ' || rpad(parts(i).name, 24) || to_char(parts(i).day, 'YYYY-MM-DD')
            || case when parts(i).day = d0 then ' <- сегодня' when parts(i).day = d0 - 1 then ' <- вчера' end
            || '  rows=' || nvl(to_char(parts(i).num_rows), 'null')
            || '  analyzed=' || to_char(parts(i).last_analyzed, 'YYYY-MM-DD HH24:MI'));
      end loop;
    end;
  begin
    one(upper(p_prefix) || to_char(d0, 'MMYYYY'));
    one(upper(p_prefix) || to_char(add_months(trunc(d0, 'MM'), 1), 'MMYYYY'));
  end show;

end monthly_stats;
/
show errors package body monthly_stats
