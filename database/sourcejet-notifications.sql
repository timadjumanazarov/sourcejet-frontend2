begin;

create table public.sourcejet_notification_outbox (
    id uuid primary key default gen_random_uuid(),
    inspection_id uuid not null references public.inspections(id) on delete cascade,
    dispatch_token uuid not null default gen_random_uuid(),
    event text not null check (event in ('created', 'assigned', 'completed', 'issues_found')),
    status text not null default 'queued' check (status in ('queued', 'processing', 'sent', 'failed', 'delivery_unknown')),
    attempts integer not null default 0,
    available_at timestamptz not null default now(),
    claimed_at timestamptz,
    sent_at timestamptz,
    unique (inspection_id, event)
);
alter table public.sourcejet_notification_outbox enable row level security;
revoke all on public.sourcejet_notification_outbox from public, anon, authenticated;
create index sourcejet_notification_ready_idx on public.sourcejet_notification_outbox(available_at)
    where status = 'queued';

create function public.sourcejet_queue_inspection_notice()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
    notice text;
begin
    if tg_op = 'INSERT' and new.status = 'new' then
        notice := 'created';
    elsif tg_op = 'UPDATE' then
        if new.inspector_user_id is not null and old.inspector_user_id is distinct from new.inspector_user_id then
            notice := 'assigned';
        elsif old.status is distinct from new.status and new.status in ('completed', 'issues_found') then
            notice := new.status;
        end if;
    end if;
    if notice is not null then
        insert into public.sourcejet_notification_outbox(inspection_id, event) values (new.id, notice)
        on conflict (inspection_id, event) do nothing;
    end if;
    return new;
end;
$$;
revoke all on function public.sourcejet_queue_inspection_notice() from public, anon, authenticated;
create trigger sourcejet_inspection_notice after insert or update of status, inspector_user_id on public.inspections
    for each row execute function public.sourcejet_queue_inspection_notice();

create function public.sourcejet_claim_notification(notification_id uuid, dispatch_key uuid)
returns table(inspection_id uuid, event text)
language sql security definer set search_path = ''
as $$
    update public.sourcejet_notification_outbox as queue
    set status = 'processing', attempts = queue.attempts + 1, claimed_at = now()
    where queue.id = notification_id and queue.dispatch_token = dispatch_key
        and queue.status = 'queued' and queue.available_at <= now()
    returning queue.inspection_id, queue.event
$$;
revoke all on function public.sourcejet_claim_notification(uuid, uuid) from public, anon, authenticated;
grant execute on function public.sourcejet_claim_notification(uuid, uuid) to service_role;

create function public.sourcejet_finish_notification(notification_id uuid, result text, retry_seconds integer)
returns boolean language plpgsql security definer set search_path = ''
as $$
begin
    if result not in ('sent', 'failed', 'retry', 'delivery_unknown') or result is null then
        raise exception 'Invalid delivery result';
    end if;
    update public.sourcejet_notification_outbox as queue
    set status = case when result = 'retry' then
                        case when queue.attempts < 5 then 'queued' else 'failed' end
                      else result end,
        sent_at = case when result = 'sent' then now() else queue.sent_at end,
        available_at = case when result = 'retry' then now() +
            make_interval(secs => greatest(60, least(3600, coalesce(retry_seconds, 60)))) else queue.available_at end
    where queue.id = notification_id and queue.status = 'processing';
    return found;
end;
$$;
revoke all on function public.sourcejet_finish_notification(uuid, text, integer) from public, anon, authenticated;
grant execute on function public.sourcejet_finish_notification(uuid, text, integer) to service_role;

commit;
