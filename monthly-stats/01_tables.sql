-- =====================================================================
-- 01_tables.sql — под STATSMGR. Настройки семейств и журнал.
-- =====================================================================
create table monthly_stats_cfg (
  owner             varchar2(128) not null,
  table_prefix      varchar2(128) not null,   -- 'CALLS_00_'  ->  CALLS_00_MMYYYY
  enabled           varchar2(1)  default 'Y' not null,
  -- NONE        — ничего не собирать, только копировать статистику на сегодня/будущее,
  -- PARTITION   — каждую ночь собрать вчерашнюю партицию (granularity PARTITION),
  -- INCREMENTAL — таблицы СЛЕДУЮЩИХ месяцев заранее переводятся в INCREMENTAL=TRUE
  --               и собираются инкрементально. Таблица, начатая без такой подготовки
  --               (например, текущая декабрьская), всё равно собирается как PARTITION.
  gather_mode       varchar2(12) default 'PARTITION' not null,
  estimate_pct      number,                   -- null = AUTO_SAMPLE_SIZE (для режима PARTITION)
  degree            number       default 8 not null,
  gather_local_idx  varchar2(1)  default 'Y' not null,  -- собирать партицию локальных индексов за вчера
  constraint monthly_stats_cfg_pk primary key (owner, table_prefix),
  constraint monthly_stats_cfg_en_ck check (enabled in ('Y','N')),
  constraint monthly_stats_cfg_gm_ck check (gather_mode in ('NONE','PARTITION','INCREMENTAL')),
  constraint monthly_stats_cfg_ix_ck check (gather_local_idx in ('Y','N'))
);

create sequence monthly_stats_run_seq;

create table monthly_stats_log (
  id              number generated always as identity primary key,
  run_id          number,
  log_time        timestamp default systimestamp not null,
  run_date        date,            -- дата, за которую выполнялся прогон (p_date)
  dry_run         varchar2(1),
  owner           varchar2(128),
  table_name      varchar2(128),
  partition_name  varchar2(128),
  action          varchar2(30),
  status          varchar2(10),    -- OK / INFO / SKIP / WARN / ERROR / DRYRUN
  num_rows        number,
  secs            number,
  message         varchar2(4000)
);
create index monthly_stats_log_run_i on monthly_stats_log(run_id);
create index monthly_stats_log_tab_i on monthly_stats_log(owner, table_name, action);

-- последний прогон: коротко
create or replace view monthly_stats_last_run as
select l.*
  from monthly_stats_log l
 where l.run_id = (select max(run_id) from monthly_stats_log)
 order by l.id;
