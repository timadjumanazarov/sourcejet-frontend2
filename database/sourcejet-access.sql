-- Apply as an administrator on an isolated copy of SourceJet first.
begin;

alter table public.inspections
    add column if not exists buyer_user_id uuid default auth.uid() references auth.users(id) on delete set null,
    add column if not exists inspector_user_id uuid references auth.users(id) on delete set null;
alter table public.inspection_messages
    add column if not exists sender_user_id uuid default auth.uid() references auth.users(id) on delete set null,
    add column if not exists media_path text;
alter table public.shipments
    add column if not exists buyer_user_id uuid references auth.users(id) on delete set null;

create index if not exists inspections_buyer_user_idx on public.inspections(buyer_user_id);
create index if not exists inspections_inspector_user_idx on public.inspections(inspector_user_id);
create index if not exists shipments_buyer_user_idx on public.shipments(buyer_user_id);

alter table public.inspections enable row level security;
alter table public.inspection_messages enable row level security;
alter table public.shipments enable row level security;
alter table public.suppliers enable row level security;

revoke all on public.inspections, public.inspection_messages, public.shipments, public.suppliers
    from public, anon, authenticated;
grant select on public.inspections, public.inspection_messages, public.shipments to authenticated;
grant insert (client_name, factory_name, product_name, country, city, address_chinese, inspection_type,
    scheduled_date, status, escrow_status, requirements) on public.inspections to authenticated;
grant update (status, requirements) on public.inspections to authenticated;
grant insert (inspection_id, sender_role, sender_name, message, media_path)
    on public.inspection_messages to authenticated;
grant select (id, name, location, category, moq, source, verified) on public.suppliers to anon, authenticated;

create or replace function public.sourcejet_staff_role()
returns text language sql stable set search_path = ''
as $$ select (select auth.jwt()) -> 'app_metadata' ->> 'sourcejet_role' $$;
revoke all on function public.sourcejet_staff_role() from public, anon;
grant execute on function public.sourcejet_staff_role() to authenticated;

create policy sourcejet_catalog_read on public.suppliers for select to anon, authenticated
    using (verified is true and coalesce(source, '') not ilike 'ai\_llm%');

create policy sourcejet_inspection_read on public.inspections for select to authenticated
    using (
        buyer_user_id = (select auth.uid())
        or (inspector_user_id = (select auth.uid()) and (select public.sourcejet_staff_role()) = 'inspector')
        or (select public.sourcejet_staff_role()) = 'admin'
    );
create policy sourcejet_inspection_create on public.inspections for insert to authenticated
    with check (
        buyer_user_id = (select auth.uid()) and inspector_user_id is null
        and status = 'new' and escrow_status = 'pending'
        and coalesce((select public.sourcejet_staff_role()), '') not in ('admin', 'inspector')
    );
create policy sourcejet_inspection_update on public.inspections for update to authenticated
    using (
        (inspector_user_id = (select auth.uid()) and (select public.sourcejet_staff_role()) = 'inspector')
        or (select public.sourcejet_staff_role()) = 'admin'
    )
    with check (
        status in ('in_progress', 'completed', 'issues_found')
        and (
            (inspector_user_id = (select auth.uid()) and (select public.sourcejet_staff_role()) = 'inspector')
            or (select public.sourcejet_staff_role()) = 'admin'
        )
    );

create policy sourcejet_message_read on public.inspection_messages for select to authenticated
    using (exists (
        select 1 from public.inspections as inspection where inspection.id = inspection_id
    ));
create policy sourcejet_message_create on public.inspection_messages for insert to authenticated
    with check (
        sender_user_id = (select auth.uid())
        and exists (
            select 1 from public.inspections as inspection
            where inspection.id = inspection_id and (
                (sender_role = 'importer' and inspection.buyer_user_id = (select auth.uid()) and media_path is null)
                or (sender_role = 'inspector' and (
                    (inspection.inspector_user_id = (select auth.uid()) and (select public.sourcejet_staff_role()) = 'inspector')
                    or (select public.sourcejet_staff_role()) = 'admin'
                ) and (media_path is null or split_part(media_path, '/', 1) = inspection.id::text))
            )
        )
    );

create policy sourcejet_shipment_read on public.shipments for select to authenticated
    using (buyer_user_id = (select auth.uid()) or (select public.sourcejet_staff_role()) = 'admin');

-- Admin-only assignment exposes neither the user's email directory nor the raw user record.
create or replace function public.sourcejet_assign_inspector(order_id uuid, inspector_email text)
returns boolean language plpgsql security definer set search_path = ''
as $$
declare
    assignee uuid;
begin
    if (select auth.uid()) is null or public.sourcejet_staff_role() is distinct from 'admin' then
        raise exception 'Access denied' using errcode = '42501';
    end if;
    select account.id into assignee
    from auth.users as account
    where lower(account.email) = lower(btrim(inspector_email))
        and account.raw_app_meta_data ->> 'sourcejet_role' = 'inspector'
        and account.email_confirmed_at is not null
    limit 1;
    if assignee is null then return false; end if;

    update public.inspections
    set inspector_user_id = assignee, inspector_name = 'SourceJet Inspector', status = 'in_progress'
    where id = order_id and status = 'new' and inspector_user_id is null;

    return found;
end;
$$;
revoke all on function public.sourcejet_assign_inspector(uuid, text) from public, anon;
grant execute on function public.sourcejet_assign_inspector(uuid, text) to authenticated;

-- Files are private. Restrictive policies also constrain broader pre-existing Storage policies.
insert into storage.buckets (id, name, public, allowed_mime_types)
values ('inspection-media', 'inspection-media', false,
    array['image/jpeg','image/png','image/webp','image/heic','video/mp4','video/quicktime','video/webm'])
on conflict (id) do update set public = false, allowed_mime_types = excluded.allowed_mime_types;

create or replace function public.sourcejet_can_access_media(object_name text, uploading boolean)
returns boolean language sql stable set search_path = ''
as $$
    select exists (
        select 1 from public.inspections as inspection
        where inspection.id::text = split_part(object_name, '/', 1)
        and (
            (not uploading and inspection.buyer_user_id = (select auth.uid()))
            or (inspection.inspector_user_id = (select auth.uid()) and (select public.sourcejet_staff_role()) = 'inspector')
            or (select public.sourcejet_staff_role()) = 'admin'
        )
    )
$$;
revoke all on function public.sourcejet_can_access_media(text, boolean) from public, anon;
grant execute on function public.sourcejet_can_access_media(text, boolean) to authenticated;

create policy sourcejet_media_anon_deny on storage.objects as restrictive for all to anon
    using (bucket_id <> 'inspection-media') with check (bucket_id <> 'inspection-media');
create policy sourcejet_media_read on storage.objects for select to authenticated
    using (bucket_id = 'inspection-media' and public.sourcejet_can_access_media(name, false));
create policy sourcejet_media_read_limit on storage.objects as restrictive for select to authenticated
    using (bucket_id <> 'inspection-media' or public.sourcejet_can_access_media(name, false));
create policy sourcejet_media_insert on storage.objects for insert to authenticated
    with check (bucket_id = 'inspection-media' and public.sourcejet_can_access_media(name, true));
create policy sourcejet_media_insert_limit on storage.objects as restrictive for insert to authenticated
    with check (bucket_id <> 'inspection-media' or public.sourcejet_can_access_media(name, true));
create policy sourcejet_media_update_deny on storage.objects as restrictive for update to authenticated
    using (bucket_id <> 'inspection-media') with check (bucket_id <> 'inspection-media');
create policy sourcejet_media_delete_deny on storage.objects as restrictive for delete to authenticated
    using (bucket_id <> 'inspection-media');

-- The existing webhook accepts unauthenticated requests. Switch it off until it is replaced.
alter table public.inspections disable trigger inspection_telegram_trigger;

commit;
