-- 1 up
CREATE TABLE nodes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL CONSTRAINT nodes_name_unique UNIQUE,
    availability text NOT NULL DEFAULT 'active' CHECK (availability IN ('active', 'disabled')),
    vcpu integer NOT NULL CHECK (vcpu > 0),
    memory_mib integer NOT NULL CHECK (memory_mib > 0),
    disk_mib integer NOT NULL CHECK (disk_mib > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (name = btrim(name) AND char_length(name) BETWEEN 1 AND 100)
);

CREATE TABLE instances (
    id uuid PRIMARY KEY,
    node_id uuid NOT NULL REFERENCES nodes (id) ON DELETE RESTRICT,
    name text NOT NULL,
    state text NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved', 'released')),
    vcpu integer NOT NULL CHECK (vcpu > 0),
    memory_mib integer NOT NULL CHECK (memory_mib > 0),
    disk_mib integer NOT NULL CHECK (disk_mib > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    CHECK (name = btrim(name) AND char_length(name) BETWEEN 1 AND 100),
    CHECK ((state = 'released') = (released_at IS NOT NULL))
);

CREATE UNIQUE INDEX instances_held_node_name_unique
    ON instances (node_id, name) WHERE released_at IS NULL;
CREATE INDEX instances_node_idx ON instances (node_id);

-- 1 down
DROP TABLE instances;
DROP TABLE nodes;

-- 2 up
ALTER TABLE instances ADD COLUMN kind text NOT NULL DEFAULT 'standalone';
ALTER TABLE instances DROP CONSTRAINT instances_state_check;
ALTER TABLE instances ADD CONSTRAINT instances_kind_state_check CHECK (
    (kind = 'standalone' AND state IN ('reserved', 'released'))
    OR (kind = 'managed' AND state IN (
        'provisioning', 'stopped', 'starting', 'running', 'stopping',
        'rebooting', 'deleting', 'error', 'released'
    ))
);

CREATE TABLE lifecycle_operations (
    id uuid PRIMARY KEY,
    instance_id uuid NOT NULL REFERENCES instances (id),
    action text NOT NULL CHECK (action IN ('provision', 'start', 'stop', 'reboot', 'delete')),
    prior_state text CHECK (prior_state IN ('stopped', 'running', 'error')),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'running', 'succeeded', 'failed')),
    attempts smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    generation bigint NOT NULL DEFAULT 1 CHECK (generation > 0),
    fence bigint NOT NULL DEFAULT 0 CHECK (fence >= 0),
    worker_until timestamptz,
    request_id text NOT NULL,
    error_code text,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    CHECK ((status = 'running') = (worker_until IS NOT NULL)),
    CHECK ((status IN ('succeeded', 'failed')) = (completed_at IS NOT NULL))
);

CREATE UNIQUE INDEX lifecycle_one_active_operation
    ON lifecycle_operations (instance_id) WHERE status IN ('pending', 'running');
CREATE INDEX lifecycle_expired_worker_idx
    ON lifecycle_operations (worker_until, id) WHERE status = 'running';

CREATE TABLE lifecycle_requests (
    key_hash text PRIMARY KEY,
    fingerprint text NOT NULL,
    operation_id uuid NOT NULL UNIQUE REFERENCES lifecycle_operations (id) DEFERRABLE INITIALLY DEFERRED
);

CREATE TABLE lifecycle_outbox (
    operation_id uuid PRIMARY KEY REFERENCES lifecycle_operations (id),
    state text NOT NULL DEFAULT 'ready' CHECK (state IN ('ready', 'dispatching', 'queued', 'blocked')),
    due_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    deliveries smallint NOT NULL DEFAULT 0 CHECK (deliveries BETWEEN 0 AND 3),
    dispatch_token uuid,
    job_id bigint,
    CHECK ((state = 'dispatching') = (dispatch_token IS NOT NULL)),
    CHECK ((state = 'queued') = (job_id IS NOT NULL))
);

CREATE INDEX lifecycle_outbox_due_idx ON lifecycle_outbox (due_at, operation_id) WHERE state <> 'blocked';

CREATE TABLE lifecycle_audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    operation_id uuid NOT NULL REFERENCES lifecycle_operations (id),
    event text NOT NULL,
    code text,
    happened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX lifecycle_audit_operation_idx ON lifecycle_audit (operation_id, id);

-- The simulator owns these records and takes only the operation lock when applying effects.
CREATE TABLE simulator_instances (
    instance_id uuid PRIMARY KEY,
    state text NOT NULL CHECK (state IN ('stopped', 'running'))
);

CREATE TABLE simulator_receipts (
    operation_id uuid PRIMARY KEY REFERENCES lifecycle_operations (id),
    state text NOT NULL CHECK (state IN ('stopped', 'running', 'released'))
);

-- 2 down
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM instances WHERE kind = 'managed') THEN
        RAISE EXCEPTION 'Use a forward migration when lifecycle data exists';
    END IF;
END
$$;

DROP TABLE simulator_receipts, simulator_instances, lifecycle_audit, lifecycle_outbox, lifecycle_requests;
DROP TABLE lifecycle_operations;
ALTER TABLE instances DROP CONSTRAINT instances_kind_state_check;
ALTER TABLE instances DROP COLUMN kind;
ALTER TABLE instances ADD CONSTRAINT instances_state_check CHECK (state IN ('reserved', 'released'));
