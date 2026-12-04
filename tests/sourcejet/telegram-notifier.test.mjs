import assert from 'node:assert/strict';
import test from 'node:test';
import { createTelegramHandler } from '../../supabase/functions/telegram-notifier/handler.mjs';

const notification = '00000000-0000-4000-8000-000000000010';
const inspection = '00000000-0000-4000-8000-000000000011';
const dispatchToken = '00000000-0000-4000-8000-000000000012';
const config = {
    SUPABASE_URL: 'https://fixture.invalid',
    SUPABASE_SERVICE_ROLE_KEY: 'fixture_only',
    TELEGRAM_BOT_TOKEN: 'fixture_only',
    TELEGRAM_CHAT_ID: '-123'
};

function setup({ duplicate = false, telegramStatus = 200, networkError = false } = {}) {
    const calls = [];
    const request = (header = dispatchToken, data = { notification_id: notification }) => new Request('https://fixture.invalid', {
        method: 'POST',
        headers: { 'x-sourcejet-dispatch-token': header },
        body: JSON.stringify(data)
    });
    const handler = createTelegramHandler({
        env: name => config[name],
        fetcher: async (url, options) => {
            const body = JSON.parse(options.body);
            calls.push({ url, body });
            if (url.endsWith('sourcejet_claim_notification')) {
                return Response.json(duplicate || body.dispatch_key !== dispatchToken ? [] : [{ inspection_id: inspection, event: 'assigned' }]);
            }
            if (url.endsWith('sourcejet_finish_notification')) return Response.json(true);
            if (networkError) throw new Error('Simulated response lost');
            const bodyResult = telegramStatus === 200 ? { ok: true } : { ok: false, parameters: { retry_after: 120 } };
            return Response.json(bodyResult, { status: telegramStatus });
        }
    });
    return { calls, request, handler };
}

test('rejects a malformed dispatch token before doing any work', async () => {
    const { calls, request, handler } = setup();
    assert.equal((await handler(request('not-a-dispatch-token'))).status, 401);
    assert.equal(calls.length, 0);
});

test('does not send when the token is valid in form but fails the database claim', async () => {
    const { calls, request, handler } = setup();
    const response = await handler(request('00000000-0000-4000-8000-000000000013'));
    assert.equal((await response.json()).result, 'already_handled');
    assert.equal(calls.length, 1);
});

test('requires an identifier and ignores caller-provided recipient and message', async () => {
    const { calls, request, handler } = setup();
    assert.equal((await handler(request(dispatchToken, { text: 'wrong' }))).status, 400);
    assert.equal(calls.length, 0);
    const response = await handler(request(dispatchToken, { notification_id: notification, chat_id: '999', text: 'wrong' }));
    assert.equal((await response.json()).result, 'sent');
    assert.deepEqual(calls[1].body, { chat_id: '-123', text: 'Inspector assigned\nSourceJet reference: ' + inspection });
    assert.equal(calls[2].body.result, 'sent');
});

test('does not send a duplicate or unclaimed notification', async () => {
    const { calls, request, handler } = setup({ duplicate: true });
    assert.equal((await (await handler(request())).json()).result, 'already_handled');
    assert.equal(calls.length, 1);
});

test('backs off after rate limiting', async () => {
    const { calls, request, handler } = setup({ telegramStatus: 429 });
    assert.equal((await (await handler(request())).json()).result, 'retry');
    assert.equal(calls[2].body.retry_seconds, 120);
});

test('does not retry a delivery with an ambiguous outcome', async () => {
    const { calls, request, handler } = setup({ networkError: true });
    assert.equal((await (await handler(request())).json()).result, 'delivery_unknown');
    assert.equal(calls[2].body.result, 'delivery_unknown');
});
