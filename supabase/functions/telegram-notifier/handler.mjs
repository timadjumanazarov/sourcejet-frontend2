const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const encoder = new TextEncoder();
const actions = {
    created: 'New inspection request',
    assigned: 'Inspector assigned',
    completed: 'Inspection report ready',
    issues_found: 'Inspection reported issues'
};

function reply(status, result) {
    return Response.json({ result }, { status });
}

async function matchesSecret(actual, expected) {
    if (!actual || !expected || expected.length < 32 || actual.length !== expected.length) return false;
    const [left, right] = await Promise.all([actual, expected].map(value =>
        crypto.subtle.digest('SHA-256', encoder.encode(value))
    ));
    const a = new Uint8Array(left);
    const b = new Uint8Array(right);
    let difference = 0;
    for (let i = 0; i < a.length; i++) difference |= a[i] ^ b[i];
    return difference === 0;
}

export function createTelegramHandler({ env, fetcher = fetch }) {
    return async request => {
        if (request.method !== 'POST') return reply(405, 'method_not_allowed');
        const secret = env('SOURCEJET_WEBHOOK_SECRET');
        if (!await matchesSecret(request.headers.get('x-sourcejet-webhook-secret'), secret)) {
            return reply(401, 'unauthorized');
        }
        const bot = env('TELEGRAM_BOT_TOKEN');
        const chat = env('TELEGRAM_CHAT_ID');
        const database = env('SUPABASE_URL');
        const serviceRole = env('SUPABASE_SERVICE_ROLE_KEY');
        if (!bot || !/^-?[0-9]+$/.test(chat ?? '') || !database || !serviceRole) {
            return reply(503, 'notification_not_configured');
        }

        let notificationId;
        try {
            const body = await request.text();
            if (body.length > 256) return reply(400, 'invalid_request');
            notificationId = JSON.parse(body).notification_id;
            if (typeof notificationId !== 'string' || !UUID.test(notificationId)) return reply(400, 'invalid_request');
        } catch {
            return reply(400, 'invalid_request');
        }

        const rpc = async (name, body) => {
            const response = await fetcher(database + '/rest/v1/rpc/' + name, {
                method: 'POST',
                headers: { apikey: serviceRole, Authorization: 'Bearer ' + serviceRole, 'Content-Type': 'application/json' },
                body: JSON.stringify(body),
                signal: AbortSignal.timeout(8000)
            });
            if (!response.ok) throw new Error('Database request failed');
            return response.json();
        };

        let job;
        try {
            const result = await rpc('sourcejet_claim_notification', { notification_id: notificationId });
            job = result[0];
        } catch {
            return reply(503, 'queue_unavailable');
        }
        if (!job) return reply(200, 'already_handled');
        let outcome = 'delivery_unknown';
        let retryAfter = 0;
        if (!Object.hasOwn(actions, job.event) || !UUID.test(job.inspection_id ?? '')) {
            outcome = 'failed';
        } else {
            try {
                const telegram = await fetcher('https://api.telegram.org/bot' + bot + '/sendMessage', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        chat_id: chat,
                        text: actions[job.event] + '\nSourceJet reference: ' + job.inspection_id
                    }),
                    signal: AbortSignal.timeout(10000)
                });
                const telegramResult = await telegram.json();
                if (telegram.ok && telegramResult.ok === true) {
                    outcome = 'sent';
                } else if (telegram.status === 429) {
                    outcome = 'retry';
                    retryAfter = Math.max(60, Math.min(3600, Number(telegramResult.parameters?.retry_after) || 60));
                } else if (telegram.status >= 400 && telegram.status < 500) {
                    outcome = 'failed';
                }
            } catch {
                // A timeout can follow a successful send. Don't resend without confirmation.
            }
        }
        try {
            await rpc('sourcejet_finish_notification', {
                notification_id: notificationId, result: outcome, retry_seconds: retryAfter
            });
        } catch {
            return reply(503, 'delivery_state_unconfirmed');
        }
        return reply(200, outcome);
    };
}
