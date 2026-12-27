\set ON_ERROR_STOP on
DO $$ BEGIN
 IF current_database() <> 'perimetr_base_qa' OR current_setting('server_encoding') <> 'UTF8' OR EXISTS (SELECT FROM pg_namespace WHERE nspname IN ('perimetr_drive','base_pilot') OR nspname LIKE 'qa_test_%') THEN RAISE EXCEPTION 'Fresh isolated evaluation database required'; END IF;
END $$;
CREATE ROLE cloud_storage_owner NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT CREATE ON DATABASE perimetr_base_qa TO cloud_storage_owner;
SET ROLE cloud_storage_owner;
\ir drive/priv/schema.sql
RESET ROLE;
REVOKE CREATE ON DATABASE perimetr_base_qa FROM cloud_storage_owner;
GRANT USAGE ON SCHEMA perimetr_drive TO perimetr_base_qa;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA perimetr_drive TO perimetr_base_qa;
GRANT UPDATE(head,content_key,modified,name,name_key,parent_id,removed,removed_by) ON perimetr_drive.nodes TO perimetr_base_qa;
GRANT UPDATE(access_level) ON perimetr_drive.grants TO perimetr_base_qa;
GRANT UPDATE(account_id,token,expires) ON perimetr_drive.locks TO perimetr_base_qa;
GRANT DELETE ON perimetr_drive.grants,perimetr_drive.devices,perimetr_drive.locks TO perimetr_base_qa;
GRANT UPDATE(received,expires,published), DELETE ON perimetr_drive.uploads TO perimetr_base_qa;
