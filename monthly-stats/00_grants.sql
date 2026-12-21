-- =====================================================================
-- 00_grants.sql — выполнять под DBA на PRIMARY (BIS5).
-- Схема-владелец кода. Если схема STATSMGR уже согласована и создана —
-- пропустите CREATE USER и выполните только GRANT.
-- Права выдаются НАПРЯМУЮ (не через роль): definer-rights PL/SQL не видит
-- привилегии ролей, а пакет читает DBA_* и вызывает DBMS_STATS по чужим таблицам.
-- =====================================================================
whenever sqlerror continue
-- create user statsmgr identified by "<пароль>" default tablespace users quota 1g on users;
whenever sqlerror exit failure

grant create session, create table, create sequence, create procedure, create job to statsmgr;
-- ANALYZE ANY: DBMS_STATS по таблицам BIS
grant analyze any to statsmgr;
-- SELECT ANY DICTIONARY: DBA_TAB_PARTITIONS, DBA_PART_COL_STATISTICS, ...
grant select any dictionary to statsmgr;
alter user statsmgr quota 1g on users;
