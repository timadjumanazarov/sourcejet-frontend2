import { createTelegramHandler } from "./handler.mjs";

Deno.serve(createTelegramHandler({ env: (name: string) => Deno.env.get(name) }));
