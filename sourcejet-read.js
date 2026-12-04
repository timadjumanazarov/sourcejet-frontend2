window.sourceJetRead = async (request) => {
    const controller = new AbortController();
    let timeout;
    try {
        return await Promise.race([
            request(controller.signal),
            new Promise((_, reject) => {
                timeout = setTimeout(() => {
                    reject(new Error('Request timed out'));
                    controller.abort();
                }, 8000);
            })
        ]);
    } finally {
        clearTimeout(timeout);
    }
};
