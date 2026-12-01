# GameVault — Todo jogo tem uma história. Conte a sua.

Rede social para jogadores: diário, avaliações, reviews, listas e feed. Inspirada no *conceito* do Letterboxd, com identidade e recursos próprios.

## Status: Etapa 1 — Fundação

| Pronto | Pendente (próximas etapas) |
|---|---|
| Esquema SQL completo + RLS + triggers + Storage (`supabase/migrations/0001_schema.sql`), testado em PostgreSQL 16 | UI/páginas (home, jogo, perfil, diário…) |
| Clientes Supabase (browser/servidor/service) e middleware de rotas protegidas | Telas de login/cadastro, Google OAuth |
| Serviço de catálogo RAWG com cache no Postgres (somente servidor) | Reviews, comentários, curtidas, feed (UI + server actions) |
| `.env.example`, `package.json`, `tsconfig.json` | Tailwind/tema, animações, skeletons |

> Nada aqui simula funcionalidade: o que está listado como pronto funciona; o resto ainda não existe.

## Estrutura de pastas

```
gamevault/
├─ supabase/migrations/0001_schema.sql   # tabelas, RLS, triggers, buckets
├─ src/
│  ├─ app/            # rotas (App Router): (auth), games/[slug], u/[username], diary, lists…
│  ├─ components/     # ui/, game/, review/, profile/, feed/, charts/
│  ├─ hooks/          # useUser, useLike, useInfiniteFeed…
│  ├─ lib/supabase/   # client.ts, server.ts (+ service client)
│  ├─ services/       # catalog/rawg.ts, reviews.ts, diary.ts, feed.ts…
│  ├─ types/          # database.ts (gerado: npm run db:types)
│  └─ middleware.ts   # renovação de sessão + proteção de rotas
├─ .env.example
└─ package.json
```

## Instalação

1. **Supabase**: crie um projeto em supabase.com.
2. **Banco**: abra *SQL Editor* e execute `supabase/migrations/0001_schema.sql` (ou `supabase db push`).
3. **Auth** (Authentication → Providers): habilite *Email* com confirmação de e-mail; habilite *Google* (Client ID/Secret do Google Cloud Console; redirect: `https://SEU-PROJETO.supabase.co/auth/v1/callback`). Em *URL Configuration*, adicione `http://localhost:3000/**` e a URL de produção.
4. **RAWG**: gere uma chave em rawg.io/apidocs.
5. Copie `.env.example` para `.env.local` e preencha.
6. Instale e rode:
   ```bash
   npm install
   npm run db:types   # opcional: gera tipos TS do banco (precisa de supabase login)
   npm run dev
   ```

## Publicação (Vercel)

Importe o repositório, cadastre as mesmas variáveis do `.env.example` (a `SUPABASE_SERVICE_ROLE_KEY` e a `RAWG_API_KEY` **sem** prefixo `NEXT_PUBLIC_`) e faça o deploy.

## Decisões de segurança e privacidade

- **RLS em todas as tabelas.** Catálogo e atividades só são gravados por servidor/triggers (`security definer`); clientes não conseguem forjar atividades nem notificações.
- **Privacidade por seção** (`profiles.privacy`: `public` / `followers` / `private`) aplicada no banco via `can_view()`; **bloqueio** em ambas as direções via `is_blocked()`.
- **Moderação**: papéis `moderator`/`admin`; usuário não consegue alterar o próprio `role` nem `is_hidden`.
- **Anti-spam**: limite por hora no banco (reviews 20, comentários 60) — complementar com rate limit de borda (ex.: Upstash/Vercel) nas rotas de API.
- **XSS**: renderize reviews como texto (React escapa por padrão); nunca use `dangerouslySetInnerHTML` com conteúdo de usuário. **SQL Injection**: use sempre o cliente Supabase/queries parametrizadas.
- **LGPD**: exclusão de conta = remover o usuário em `auth.users` (via server action com service role); `ON DELETE CASCADE` apaga perfil, reviews, diário, listas, etc. Armazena-se apenas e-mail, username e conteúdo que o usuário publica. Falta, nas próximas etapas: política de privacidade, consentimento no cadastro e exportação de dados.
- **Catálogo**: confirme termos de uso comercial, limites e atribuição da RAWG (ou IGDB) antes do lançamento.

## Roteiro das próximas etapas

1. **Etapa 2 — Auth + shell**: Tailwind (tema escuro/claro), layout, login/cadastro/recuperação/Google, página de configurações.
2. **Etapa 3 — Catálogo**: busca com filtros, página do jogo, ações de status/backlog/favorito.
3. **Etapa 4 — Avaliações e reviews**: estrelas 0,5–5, categorias, spoilers, curtidas e comentários.
4. **Etapa 5 — Social**: perfil, seguidores, feed, notificações, listas, diário.
5. **Etapa 6 — Polimento**: moderação, skeletons, transições, acessibilidade, testes.
6. **Depois do MVP**: estatísticas, Gaming Wrapped, Tier Lists, recomendações, GameVault Plus.
