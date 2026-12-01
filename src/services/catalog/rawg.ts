import "server-only";
import { z } from "zod";
import { createServiceClient } from "@/lib/supabase/server";

/**
 * Serviço de catálogo (RAWG). Roda SOMENTE no servidor: a chave nunca vai ao browser.
 * Estratégia: busca na API -> grava/atualiza no Postgres (cache) -> app lê do Postgres.
 *
 * ⚠ Antes de ir a produção, confirme as condições de uso comercial, limites de
 * requisições e a exigência de atribuição (link para a RAWG) no plano que você usa.
 */

const BASE = "https://api.rawg.io/api";
const TTL_MS = 7 * 24 * 60 * 60 * 1000; // revalida após 7 dias

const Named = z.object({ id: z.number(), name: z.string(), slug: z.string() });

const RawgGame = z.object({
  id: z.number(),
  slug: z.string(),
  name: z.string(),
  description_raw: z.string().nullish(),
  released: z.string().nullish(),
  background_image: z.string().nullish(),
  background_image_additional: z.string().nullish(),
  developers: z.array(Named).default([]),
  publishers: z.array(Named).default([]),
  genres: z.array(Named).default([]),
  platforms: z.array(z.object({ platform: Named })).default([]),
});

async function rawg<S extends z.ZodTypeAny>(path: string, params: Record<string, string>, schema: S): Promise<z.infer<S>> {
  const key = process.env.RAWG_API_KEY;
  if (!key) throw new Error("RAWG_API_KEY não configurada (veja .env.example)");
  const url = new URL(BASE + path);
  url.searchParams.set("key", key);
  Object.entries(params).forEach(([k, v]) => url.searchParams.set(k, v));
  const res = await fetch(url, { next: { revalidate: 3600 } });
  if (!res.ok) throw new Error(`RAWG ${res.status} em ${path}`);
  return schema.parse(await res.json());
}

export async function searchGames(query: string, opts: { page?: number; genres?: string; platforms?: string; dates?: string } = {}) {
  const schema = z.object({
    count: z.number(),
    results: z.array(z.object({ id: z.number(), slug: z.string(), name: z.string(),
      released: z.string().nullish(), background_image: z.string().nullish() })),
  });
  return rawg("/games", {
    search: query, page_size: "20", page: String(opts.page ?? 1),
    ...(opts.genres ? { genres: opts.genres } : {}),
    ...(opts.platforms ? { platforms: opts.platforms } : {}),
    ...(opts.dates ? { dates: opts.dates } : {}),
  }, schema);
}

/** Retorna o jogo do cache; busca na RAWG e grava se não existir ou estiver velho. */
export async function getOrCacheGame(slug: string) {
  const db = createServiceClient();
  const { data: cached } = await db.from("games").select("*").eq("slug", slug).maybeSingle();
  if (cached && Date.now() - new Date(cached.cached_at).getTime() < TTL_MS) return cached;

  const g: z.infer<typeof RawgGame> = await rawg(`/games/${encodeURIComponent(slug)}`, {}, RawgGame);

  const { data: game, error } = await db.from("games").upsert({
    external_id: g.id, provider: "rawg", slug: g.slug, name: g.name,
    summary: g.description_raw ?? null,
    cover_url: g.background_image ?? null,
    banner_url: g.background_image_additional ?? g.background_image ?? null,
    release_date: g.released ?? null,
    developers: g.developers.map((d) => d.name),
    publishers: g.publishers.map((p) => p.name),
    cached_at: new Date().toISOString(),
  }, { onConflict: "external_id" }).select().single();
  if (error) throw error;

  // gêneros e plataformas (upsert dos catálogos + relações)
  if (g.genres.length) {
    await db.from("genres").upsert(g.genres.map((x) => ({ external_id: x.id, slug: x.slug, name: x.name })), { onConflict: "external_id" });
    const { data: rows } = await db.from("genres").select("id").in("external_id", g.genres.map((x) => x.id));
    await db.from("game_genres").upsert((rows ?? []).map((r) => ({ game_id: game.id, genre_id: r.id })));
  }
  if (g.platforms.length) {
    const ps = g.platforms.map((x) => x.platform);
    await db.from("platforms").upsert(ps.map((x) => ({ external_id: x.id, slug: x.slug, name: x.name })), { onConflict: "external_id" });
    const { data: rows } = await db.from("platforms").select("id").in("external_id", ps.map((x) => x.id));
    await db.from("game_platforms").upsert((rows ?? []).map((r) => ({ game_id: game.id, platform_id: r.id })));
  }
  return game;
}
