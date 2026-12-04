-- Install only after the Edge Function and both Vault entries have been configured.
-- Vault names: sourcejet_project_url and sourcejet_webhook_secret.
begin;
create extension if not exists pg_net;
create extension if not exists pg_cron;

create function public.sourcejet_dispatch_notifications()
returns integer language plpgsql security definer set search_path = ''
as $$
declare
    project_url text;
    webhook_secret text;
    queued_id uuid;
    dispatched integer := 0;
begin
    select decrypted_secret into project_url from vault.decrypted_secrets where name = 'sourcejet_project_url';
    select decrypted_secret into webhook_secret from vault.decrypted_secrets where name = 'sourcejet_webhook_secret';
    if project_url is null or project_url !~ '^https://[a-z0-9]+\.supabase\.co/?$'
       or webhook_secret is null or length(webhook_secret) < 32 then
        return 0;
    end if;

    -- An interrupted send may already have reached Telegram.
    update public.sourcejet_notification_outbox set status = 'delivery_unknown'
    where status = 'processing' and claimed_at < now() - interval '2 minutes';

    for queued_id in
        select id from public.sourcejet_notification_outbox
        where status = 'queued' and available_at <= now()
        order by available_at limit 10
    loop
        perform net.http_post(
            url := rtrim(project_url, '/') || '/functions/v1/telegram-notifier',
            headers := jsonb_build_object('Content-Type', 'application/json', 'X-SourceJet-Webhook-Secret', webhook_secret),
            body := jsonb_build_object('notification_id', queued_id),
            timeout_milliseconds := 30000
        );
        dispatched := dispatched + 1;
    end loop;
    return dispatched;
end;
$$;
revoke all on function public.sourcejet_dispatch_notifications() from public, anon, authenticated, service_role;
select cron.schedule('sourcejet-telegram-dispatch', '* * * * *', 'select public.sourcejet_dispatch_notifications()');
commit;
