-- Parent fixture for a NEW isolated UTF-8 PostgreSQL database, installed once.
BEGIN;
CREATE SCHEMA perimetr_drive;
REVOKE ALL ON SCHEMA perimetr_drive FROM PUBLIC;

CREATE TABLE perimetr_drive.installations (
    organization text COLLATE "C" PRIMARY KEY,
    fixture integer NOT NULL CHECK (fixture = 1)
);

CREATE TABLE perimetr_drive.nodes (
    workspace_id text COLLATE "C" NOT NULL,
    id text COLLATE "C" NOT NULL CHECK (id ~ '^[0-9a-f]{32}$'),
    root_id text COLLATE "C" NOT NULL,
    parent_id text COLLATE "C",
    owner_id text COLLATE "C",
    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND 255),
    name_key text COLLATE "C" NOT NULL,
    content_key text COLLATE "C" NOT NULL,
    removed boolean NOT NULL DEFAULT false,
    removed_by text COLLATE "C",
    CHECK (removed = (removed_by IS NOT NULL)),
    modified timestamptz NOT NULL DEFAULT clock_timestamp(),
    head integer CHECK (head > 0),
    link_type text COLLATE "C",
    link_id text COLLATE "C",
    PRIMARY KEY (workspace_id, id),
    UNIQUE (workspace_id, root_id, id),
    FOREIGN KEY (workspace_id, root_id) REFERENCES perimetr_drive.nodes (workspace_id, id),
    FOREIGN KEY (workspace_id, root_id, parent_id)
        REFERENCES perimetr_drive.nodes (workspace_id, root_id, id),
    CHECK ((link_type IS NULL) = (link_id IS NULL)),
    CHECK (head IS NULL OR link_type IS NULL),
    CHECK ((parent_id IS NULL AND owner_id IS NOT NULL AND id = root_id AND head IS NULL)
        OR (parent_id IS NOT NULL AND owner_id IS NULL AND id <> root_id AND id <> parent_id))
);

CREATE UNIQUE INDEX drive_roots ON perimetr_drive.nodes (workspace_id, owner_id, name_key)
    WHERE parent_id IS NULL AND NOT removed;
CREATE UNIQUE INDEX drive_siblings ON perimetr_drive.nodes (workspace_id, parent_id, name_key)
    WHERE parent_id IS NOT NULL AND NOT removed;
CREATE INDEX drive_children ON perimetr_drive.nodes (workspace_id, parent_id, id);
CREATE INDEX drive_links ON perimetr_drive.nodes (workspace_id, link_type, link_id, id)
    WHERE link_type IS NOT NULL;

CREATE INDEX drive_bin ON perimetr_drive.nodes (workspace_id, removed_by) WHERE removed;

-- A sealed upload is an immutable object. Versions (including restores) share it.
CREATE TABLE perimetr_drive.uploads (
    workspace_id text COLLATE "C" NOT NULL,
    id text COLLATE "C" NOT NULL,
    account_id text COLLATE "C" NOT NULL,
    scope text COLLATE "C",
    anchor text COLLATE "C" NOT NULL,
    target bytea NOT NULL,
    total bigint CHECK (total BETWEEN 0 AND 1099511627776),
    received bigint NOT NULL DEFAULT 0 CHECK (received BETWEEN 0 AND 1099511627776),
    expires timestamptz NOT NULL DEFAULT clock_timestamp() + interval '24 hours',
    published boolean NOT NULL DEFAULT false,
    PRIMARY KEY (workspace_id, id),
    FOREIGN KEY (workspace_id, anchor) REFERENCES perimetr_drive.nodes (workspace_id, id),
    CHECK (received <= total)
);
CREATE INDEX drive_resume ON perimetr_drive.uploads (workspace_id, account_id, target)
    WHERE NOT published;
CREATE INDEX drive_expiry ON perimetr_drive.uploads (workspace_id, expires) WHERE NOT published;

CREATE TABLE perimetr_drive.chunks (
    workspace_id text COLLATE "C" NOT NULL,
    upload_id text COLLATE "C" NOT NULL,
    start_byte bigint NOT NULL CHECK (start_byte >= 0 AND start_byte % 1048576 = 0),
    payload bytea NOT NULL CHECK (octet_length(payload) BETWEEN 1 AND 1048576),
    digest bytea NOT NULL CHECK (octet_length(digest) = 32),
    PRIMARY KEY (workspace_id, upload_id, start_byte),
    FOREIGN KEY (workspace_id, upload_id) REFERENCES perimetr_drive.uploads (workspace_id, id)
        ON DELETE CASCADE
);
ALTER TABLE perimetr_drive.chunks ALTER COLUMN payload SET STORAGE EXTERNAL;

CREATE TABLE perimetr_drive.versions (
    workspace_id text COLLATE "C" NOT NULL,
    file_id text COLLATE "C" NOT NULL,
    version integer NOT NULL CHECK (version > 0),
    payload bytea CHECK (octet_length(payload) <= 1048576),
    upload_id text COLLATE "C",
    object_size bigint,
    -- NULL if nobody knows it: the version is older than this column. There is no default, so a
    -- program that does not know the column leaves it empty, and not with a wrong time.
    created timestamptz,
    size bigint GENERATED ALWAYS AS (coalesce(object_size, octet_length(payload)::bigint)) STORED,
    CHECK ((payload IS NOT NULL AND upload_id IS NULL AND object_size IS NULL)
        OR (payload IS NULL AND upload_id IS NOT NULL AND object_size IS NOT NULL
            AND object_size BETWEEN 1048577 AND 1099511627776)),
    FOREIGN KEY (workspace_id, upload_id) REFERENCES perimetr_drive.uploads (workspace_id, id),
    PRIMARY KEY (workspace_id, file_id, version),
    FOREIGN KEY (workspace_id, file_id) REFERENCES perimetr_drive.nodes (workspace_id, id)
);

CREATE INDEX drive_version_objects ON perimetr_drive.versions (workspace_id, upload_id)
    WHERE upload_id IS NOT NULL;

CREATE TABLE perimetr_drive.grants (
    workspace_id text COLLATE "C" NOT NULL,
    root_id text COLLATE "C" NOT NULL,
    account_id text COLLATE "C" NOT NULL,
    access_level text NOT NULL CHECK (access_level IN ('read', 'write')),
    PRIMARY KEY (workspace_id, root_id, account_id),
    FOREIGN KEY (workspace_id, root_id) REFERENCES perimetr_drive.nodes (workspace_id, id)
);

CREATE INDEX drive_recipients ON perimetr_drive.grants (workspace_id, account_id);
CREATE TABLE perimetr_drive.locks (
    workspace_id text COLLATE "C" NOT NULL,
    node_id text COLLATE "C" NOT NULL,
    account_id text COLLATE "C" NOT NULL,
    token text NOT NULL,
    expires timestamptz NOT NULL,
    PRIMARY KEY (workspace_id, node_id),
    FOREIGN KEY (workspace_id, node_id) REFERENCES perimetr_drive.nodes (workspace_id, id)
);

-- Base issues a random DAV password and persists only its digest.
CREATE TABLE perimetr_drive.devices (
    workspace_id text COLLATE "C" NOT NULL,
    root_id text COLLATE "C" NOT NULL,
    account_id text COLLATE "C" NOT NULL,
    digest text PRIMARY KEY,
    FOREIGN KEY (workspace_id, root_id) REFERENCES perimetr_drive.nodes (workspace_id, id),
    UNIQUE (workspace_id, root_id, account_id)
);

REVOKE ALL ON ALL TABLES IN SCHEMA perimetr_drive FROM PUBLIC;
COMMIT;
