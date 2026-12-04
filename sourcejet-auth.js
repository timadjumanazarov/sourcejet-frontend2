window.sourceJetEscape = value => String(value ?? '').replace(/[&<>"']/g, character => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
})[character]);

window.sourceJetRequireAccess = async (client, options = {}) => {
    const tr = (ru, en) => localStorage.getItem('sourcejet_lang') === 'ru' ? ru : en;
    const panel = document.createElement('section');
    panel.id = 'sourcejet-access';
    panel.className = 'mx-auto my-12 max-w-md space-y-5 rounded-2xl border border-purple-900 bg-slate-900 p-6 text-white';
    panel.setAttribute('aria-live', 'polite');
    panel.textContent = tr('Проверяем доступ…', 'Checking access…');
    document.body.prepend(panel);

    let user;
    let failed = false;
    try {
        if (!client) throw new Error('Missing auth client');
        const result = await client.auth.getUser();
        user = result.data?.user;
        failed = Boolean(result.error && result.error.name !== 'AuthSessionMissingError');
    } catch {
        failed = true;
    }
    const role = user?.app_metadata?.sourcejet_role;
    if (user && (!options.staff || role === 'inspector' || role === 'admin')) {
        panel.remove();
        document.body.setAttribute('data-sourcejet-authenticated', '');
        window.sourceJetUser = user;
        const signOut = document.createElement('button');
        signOut.type = 'button';
        signOut.className = 'mx-4 mt-3 block rounded-lg border border-purple-600 px-4 py-2 text-sm text-white';
        signOut.textContent = tr('Выйти', 'Sign out');
        signOut.onclick = async () => {
            await client.auth.signOut({ scope: 'local' });
            window.location.reload();
        };
        document.body.prepend(signOut);
        return user;
    }

    const title = document.createElement('h1');
    title.className = 'text-2xl font-bold';
    title.textContent = user ? tr('Доступ ограничен', 'Access restricted') : tr('Вход в SourceJet', 'Sign in to SourceJet');
    const status = document.createElement('p');
    const home = document.createElement('a');
    home.className = 'block text-cyan-300';
    home.href = 'index.html';
    home.textContent = tr('На главную', 'Back to SourceJet');
    panel.replaceChildren(title, status, home);
    if (user) {
        status.textContent = tr('Этот раздел доступен только инспекторам и администраторам.', 'This page is for inspectors and administrators.');
        const signOut = document.createElement('button');
        signOut.className = 'rounded-lg border border-purple-600 px-4 py-2 text-sm';
        signOut.textContent = tr('Войти под другим аккаунтом', 'Use a different account');
        signOut.onclick = async () => {
            await client.auth.signOut({ scope: 'local' });
            window.location.reload();
        };
        panel.append(signOut);
        return null;
    }
    status.textContent = failed
        ? tr('Не удалось проверить сессию. Обновите страницу или попробуйте войти.', 'We could not verify your session. Reload or try signing in.')
        : tr('Получите ссылку для входа по электронной почте.', 'Get a sign-in link by email.');

    const form = document.createElement('form');
    form.className = 'space-y-3';
    const label = document.createElement('label');
    label.className = 'block text-sm font-semibold';
    label.htmlFor = 'sourcejet-email';
    label.textContent = tr('Электронная почта', 'Email');
    const email = document.createElement('input');
    email.id = 'sourcejet-email';
    email.type = 'email';
    email.autocomplete = 'email';
    email.required = true;
    email.className = 'block w-full rounded-xl border border-purple-900 bg-slate-950 px-4 py-3';
    const submit = document.createElement('button');
    submit.type = 'submit';
    submit.className = 'rounded-lg bg-purple-700 px-4 py-3 font-bold';
    submit.textContent = tr('Отправить ссылку', 'Send sign-in link');
    form.append(label, email, submit);
    panel.insertBefore(form, home);
    form.onsubmit = async event => {
        event.preventDefault();
        if (!client || submit.disabled) return;
        submit.disabled = true;
        try {
            const redirect = new URL(window.location.href);
            redirect.hash = '';
            for (const parameter of ['code', 'token', 'error', 'error_code', 'error_description']) {
                redirect.searchParams.delete(parameter);
            }
            const { error } = await client.auth.signInWithOtp({
                email: email.value.trim(),
                options: { emailRedirectTo: redirect.href, shouldCreateUser: !options.staff }
            });
            if (error) throw error;
            status.textContent = tr('Ссылка отправлена. Проверьте почту.', 'Check your email for the sign-in link.');
        } catch {
            status.textContent = tr('Не удалось отправить ссылку. Попробуйте ещё раз.', 'Could not send a link. Try again.');
        } finally {
            submit.disabled = false;
        }
    };
    return null;
};

window.sourceJetMediaLink = async (client, bucketPath, orderId) => {
    if (typeof bucketPath !== 'string' || !bucketPath.startsWith(orderId + '/') || !orderId) return '';
    const { data, error } = await client.storage.from('inspection-media').createSignedUrl(bucketPath, 300);
    if (error || !data?.signedUrl) return '';
    return data.signedUrl.startsWith('https://') ? data.signedUrl : '';
};
