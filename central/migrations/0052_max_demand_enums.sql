-- migrate:up

SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '1min';

-- The meter's current maximum demand per quantity, each stamped by its own
-- time of maximum, and the power units it is kept in. A value added here
-- cannot be used in the transaction that adds it: 0053 uses them.
ALTER TYPE store.stored_store ADD VALUE 'max_demand' AFTER 'load_survey';
ALTER TYPE store.stored_unit ADD VALUE 'W' AFTER 'kVAh';
ALTER TYPE store.stored_unit ADD VALUE 'kW' AFTER 'W';
ALTER TYPE store.stored_unit ADD VALUE 'VA' AFTER 'kW';
ALTER TYPE store.stored_unit ADD VALUE 'kVA' AFTER 'VA';

-- migrate:down
-- Forward only. Undo with a new migration.
