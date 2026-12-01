-- migrate:up

-- No JIT compilation in this database, for every role. The health views'
-- lateral lookups make the planner's estimates large enough to compile, and
-- compiling cost more than the query: health.problems took 16 s with it and
-- 1.3 s without, on a store of a few weeks' readings from ~400 meters. A
-- database setting, so the server's other databases keep their own; it
-- holds for sessions started after it. pg_dump leaves it out unless run with
-- --create, so a restore into an existing database sets it again
-- (skills/minnalavu-ops/store-move.md).
-- contract: central/test/health.sql
DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I SET jit = off', current_database());
END
$$;

-- migrate:down
-- Forward only. Undo with a new migration.
