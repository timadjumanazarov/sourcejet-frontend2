-- Isolated PostgreSQL fixture. Never apply to a hosted database.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create schema auth;
create schema storage;
create function auth.uid() returns uuid language sql stable
as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable
as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb) $$;
grant usage on schema auth, storage to anon, authenticated, service_role;
create table auth.users (id uuid primary key, email text, raw_app_meta_data jsonb, email_confirmed_at timestamptz);
create table public.inspections (
 id uuid primary key default gen_random_uuid(), client_name text, inspector_name text, factory_name text, product_name text, country text, city text,
 address_chinese text, inspection_type text not null, scheduled_date date, status text, escrow_status text, requirements jsonb
);
create table public.inspection_messages (
 id uuid primary key default gen_random_uuid(), inspection_id uuid references public.inspections(id),
 sender_role text, sender_name text, message text
);
create table public.shipments (id uuid primary key default gen_random_uuid());
create table public.suppliers (id uuid primary key default gen_random_uuid(), name text, location text,
 category text, moq text, source text, verified boolean, private_note text);
create table storage.buckets (id text primary key, name text, public boolean, allowed_mime_types text[]);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text);
alter table storage.objects enable row level security;
grant select, insert, update, delete on storage.objects to anon, authenticated;
create policy fixture_legacy_storage on storage.objects for all to anon, authenticated using (true) with check (true);
grant all on public.inspections, public.inspection_messages, public.shipments, public.suppliers to anon, authenticated;
create function public.fixture_legacy_telegram() returns trigger language plpgsql
as $$ begin raise exception 'Legacy notification trigger ran'; end $$;
create trigger inspection_telegram_trigger after insert or update on public.inspections
for each row execute function public.fixture_legacy_telegram();

\ir ../../database/sourcejet-access.sql
\ir ../../database/sourcejet-notifications.sql

create function public.fixture_assert(passed boolean, scenario text) returns void language plpgsql
as $$ begin if passed is distinct from true then raise exception 'Failed: %', scenario; end if; end $$;
insert into auth.users values
 ('00000000-0000-4000-8000-000000000001','buyer@example.test','{}',now()),
 ('00000000-0000-4000-8000-000000000002','another@example.test','{}',now()),
 ('00000000-0000-4000-8000-000000000003','inspector@example.test','{"sourcejet_role":"inspector"}',now()),
 ('00000000-0000-4000-8000-000000000004','admin@example.test','{"sourcejet_role":"admin"}',now());
insert into public.suppliers(name,source,verified,private_note) values ('Approved','manual',true,'private'),
 ('Generated','ai_llm_real',true,'private'),('Unreviewed','manual',false,'private');

set role anon;
select public.fixture_assert((select array_agg(name) from public.suppliers) = array['Approved'], 'guest catalog filtering');
select public.fixture_assert(not has_column_privilege('public.suppliers','private_note','SELECT'), 'private supplier column');
select public.fixture_assert(not has_table_privilege('public.inspections','SELECT'), 'guest cannot read inspections');
select public.fixture_assert(not has_function_privilege('public.sourcejet_claim_notification(uuid,uuid)','EXECUTE'), 'guest cannot claim notifications');
reset role;

set role authenticated;
select set_config('request.jwt.claims','{"app_metadata":{}}',false);
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000001',false);
insert into public.inspections(factory_name,inspection_type,status,escrow_status)
    values ('Fixture Factory','Factory Audit','new','pending');
select id as order_id from public.inspections \gset
select public.fixture_assert((select count(*) from public.inspections) = 1, 'buyer sees their order');
select public.fixture_assert(not has_column_privilege('public.inspections','escrow_status','UPDATE'), 'buyer cannot write escrow');
insert into public.inspection_messages(inspection_id,sender_role,sender_name,message)
    values (:'order_id','importer','Buyer','Test message');

select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000002',false);
select public.fixture_assert((select count(*) from public.inspections) = 0, 'other buyer cannot see order');
select public.fixture_assert((select count(*) from public.inspection_messages) = 0, 'other buyer cannot see messages');
select public.fixture_assert(not has_function_privilege('public.sourcejet_claim_notification(uuid,uuid)','EXECUTE'), 'user cannot claim notifications');

select set_config('request.jwt.claims','{"app_metadata":{"sourcejet_role":"inspector"}}',false);
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000003',false);
select public.fixture_assert((select count(*) from public.inspections) = 0, 'inspector cannot see unassigned order');

select set_config('request.jwt.claims','{"app_metadata":{"sourcejet_role":"admin"}}',false);
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000004',false);
select public.fixture_assert(public.sourcejet_assign_inspector(:'order_id','inspector@example.test'), 'admin assigns inspector');

select set_config('request.jwt.claims','{"app_metadata":{"sourcejet_role":"inspector"}}',false);
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000003',false);
select public.fixture_assert((select count(*) from public.inspections) = 1, 'assigned inspector sees order');
insert into storage.objects(bucket_id,name) values ('inspection-media', :'order_id' || '/test.jpg');
select public.fixture_assert((select count(*) from storage.objects) = 1, 'assigned inspector sees private photo');
update public.inspections set status = 'completed' where id = :'order_id';

select set_config('request.jwt.claims','{"app_metadata":{}}',false);
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000001',false);
select public.fixture_assert((select status from public.inspections) = 'completed', 'buyer sees completed inspection');
select public.fixture_assert((select count(*) from storage.objects) = 1, 'owner sees private photo');
select set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000002',false);
select public.fixture_assert((select count(*) from storage.objects) = 0, 'other buyer cannot read private photo');
reset role;
set role anon;
select public.fixture_assert((select count(*) from storage.objects) = 0, 'guest cannot read private photo');
reset role;
select public.fixture_assert((select array_agg(event order by event) from public.sourcejet_notification_outbox)
    = array['assigned','completed','created'], 'expected inspection notifications');
select id as message_id, dispatch_token as message_key from public.sourcejet_notification_outbox where event = 'assigned' \gset

set role service_role;
select public.fixture_assert((select count(*) from public.sourcejet_claim_notification(:'message_id', '00000000-0000-4000-8000-000000000099')) = 0, 'incorrect dispatch token cannot claim');
select public.fixture_assert((select count(*) from public.sourcejet_claim_notification(:'message_id', :'message_key')) = 1, 'first worker claims assignment');
select public.fixture_assert((select count(*) from public.sourcejet_claim_notification(:'message_id', :'message_key')) = 0, 'duplicate worker cannot claim assignment');
select public.fixture_assert(public.sourcejet_finish_notification(:'message_id','sent',0), 'worker records delivery');
reset role;
select public.fixture_assert((select status from public.sourcejet_notification_outbox where id = :'message_id') = 'sent', 'delivery persisted');
