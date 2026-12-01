-- =====================================================================
-- GameVault — Esquema inicial (Supabase / PostgreSQL)
-- Execute no SQL Editor do Supabase ou via `supabase db push`.
-- =====================================================================

create extension if not exists citext;
create extension if not exists pg_trgm;

-- ---------------------------------------------------------------------
-- Tipos
-- ---------------------------------------------------------------------
create type game_status   as enum ('played', 'completed', 'playing', 'abandoned', 'paused');
create type report_reason as enum ('spam', 'harassment', 'personal_info', 'inappropriate', 'other');
create type report_status as enum ('open', 'reviewing', 'resolved', 'dismissed');
create type notif_type    as enum ('follow', 'like_review', 'like_list', 'like_comment', 'comment', 'reply', 'mention');
create type activity_type as enum ('rated', 'reviewed', 'completed', 'platinum', 'favorited', 'list_created', 'list_updated', 'started', 'backlog_added');
create type user_role     as enum ('user', 'moderator', 'admin');

-- ---------------------------------------------------------------------
-- Utilitários
-- ---------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

-- ---------------------------------------------------------------------
-- Catálogo (espelho/cache da API externa)
-- ---------------------------------------------------------------------
create table public.platforms (
  id          integer generated always as identity primary key,
  external_id integer unique,
  slug        text not null unique,
  name        text not null
);

create table public.genres (
  id          integer generated always as identity primary key,
  external_id integer unique,
  slug        text not null unique,
  name        text not null
);

create table public.games (
  id           bigint generated always as identity primary key,
  external_id  integer not null unique,           -- id na RAWG/IGDB
  provider     text not null default 'rawg',
  slug         text not null unique,
  name         text not null,
  summary      text,
  cover_url    text,
  banner_url   text,
  release_date date,
  developers   text[] not null default '{}',
  publishers   text[] not null default '{}',
  screenshots  text[] not null default '{}',
  trailer_url  text,
  cached_at    timestamptz not null default now()
);
create index games_name_trgm_idx   on public.games using gin (name gin_trgm_ops);
create index games_release_idx     on public.games (release_date desc);

create table public.game_genres (
  game_id  bigint  not null references public.games(id)  on delete cascade,
  genre_id integer not null references public.genres(id) on delete cascade,
  primary key (game_id, genre_id)
);
create index game_genres_genre_idx on public.game_genres (genre_id);

create table public.game_platforms (
  game_id     bigint  not null references public.games(id)     on delete cascade,
  platform_id integer not null references public.platforms(id) on delete cascade,
  primary key (game_id, platform_id)
);
create index game_platforms_platform_idx on public.game_platforms (platform_id);

-- ---------------------------------------------------------------------
-- Perfis
-- ---------------------------------------------------------------------
create table public.profiles (
  id                 uuid primary key references auth.users(id) on delete cascade,
  username           citext not null unique
                       check (username ~ '^[a-zA-Z0-9_]{3,20}$'),
  display_name       text check (char_length(display_name) <= 50),
  avatar_url         text,
  banner_url         text,
  bio                text check (char_length(bio) <= 300),
  favorite_platforms integer[] not null default '{}',
  favorite_genres    integer[] not null default '{}',
  -- 4 jogos favoritos em destaque (ordem = posição no array)
  featured_games     bigint[] not null default '{}'
                       check (cardinality(featured_games) <= 4),
  -- 'public' | 'followers' | 'private' por seção
  privacy            jsonb not null default
    '{"library":"public","diary":"public","stats":"public","activity":"public","lists":"public"}',
  role               user_role not null default 'user',
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create trigger profiles_updated before update on public.profiles
  for each row execute function public.set_updated_at();

-- Cria o perfil automaticamente no cadastro (e-mail ou Google)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  base text;
  candidate text;
  n int := 0;
begin
  base := regexp_replace(
            lower(coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1))),
            '[^a-z0-9_]', '', 'g');
  if char_length(base) < 3 then base := 'player' || base; end if;
  base := left(base, 16);
  candidate := base;
  while exists (select 1 from public.profiles where username = candidate) loop
    n := n + 1;
    candidate := base || n::text;
  end loop;

  insert into public.profiles (id, username, display_name, avatar_url)
  values (new.id, candidate,
          coalesce(new.raw_user_meta_data->>'full_name', candidate),
          new.raw_user_meta_data->>'avatar_url');
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- Relações sociais
-- ---------------------------------------------------------------------
create table public.follows (
  follower_id  uuid not null references public.profiles(id) on delete cascade,
  following_id uuid not null references public.profiles(id) on delete cascade,
  created_at   timestamptz not null default now(),
  primary key (follower_id, following_id),
  check (follower_id <> following_id)
);
create index follows_following_idx on public.follows (following_id);

create table public.blocks (
  blocker_id uuid not null references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index blocks_blocked_idx on public.blocks (blocked_id);

-- Há bloqueio em qualquer direção entre a e b?
create or replace function public.is_blocked(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.blocks
    where (blocker_id = a and blocked_id = b) or (blocker_id = b and blocked_id = a)
  );
$$;

create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and role in ('moderator', 'admin'));
$$;

-- O usuário atual pode ver a seção `section` de `owner`?
create or replace function public.can_view(owner uuid, section text)
returns boolean language sql stable security definer set search_path = public as $$
  select
    case
      when owner = auth.uid() then true
      when public.is_blocked(owner, auth.uid()) then false
      else coalesce((
        select case p.privacy->>section
                 when 'public'    then true
                 when 'followers' then exists (
                   select 1 from public.follows f
                   where f.follower_id = auth.uid() and f.following_id = owner)
                 else false
               end
        from public.profiles p where p.id = owner
      ), false)
    end;
$$;

-- ---------------------------------------------------------------------
-- Biblioteca do usuário (status, backlog, desejos, favoritos, platina)
-- ---------------------------------------------------------------------
create table public.game_logs (
  id          bigint generated always as identity primary key,
  user_id     uuid   not null references public.profiles(id) on delete cascade,
  game_id     bigint not null references public.games(id)    on delete cascade,
  status      game_status,
  in_backlog  boolean not null default false,
  in_wishlist boolean not null default false,
  is_favorite boolean not null default false,
  is_platinum boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (user_id, game_id)
);
create index game_logs_game_idx   on public.game_logs (game_id);
create index game_logs_user_status_idx on public.game_logs (user_id, status);
create trigger game_logs_updated before update on public.game_logs
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Avaliações (nota geral + categorias opcionais)
-- ---------------------------------------------------------------------
create table public.ratings (
  id         bigint generated always as identity primary key,
  user_id    uuid   not null references public.profiles(id) on delete cascade,
  game_id    bigint not null references public.games(id)    on delete cascade,
  overall    numeric(2,1) not null
               check (overall between 0.5 and 5.0 and (overall * 2) = floor(overall * 2)),
  -- {"story":4.5,"gameplay":5,"art":4,"music":3.5,"characters":4,"performance":3,
  --  "setting":4,"replayability":2.5,"emotion":5}  — todas opcionais
  categories jsonb not null default '{}'
               check (jsonb_typeof(categories) = 'object'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, game_id)
);
create index ratings_game_idx on public.ratings (game_id);
create trigger ratings_updated before update on public.ratings
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Reviews
-- ---------------------------------------------------------------------
create table public.reviews (
  id           bigint generated always as identity primary key,
  user_id      uuid   not null references public.profiles(id) on delete cascade,
  game_id      bigint not null references public.games(id)    on delete cascade,
  title        text check (char_length(title) <= 120),
  body         text not null check (char_length(body) between 1 and 10000),
  rating       numeric(2,1) check (rating between 0.5 and 5.0 and (rating * 2) = floor(rating * 2)),
  platform_id  integer references public.platforms(id),
  hours_played numeric(7,1) check (hours_played >= 0),
  completed    boolean not null default false,
  has_spoilers boolean not null default false,
  is_hidden    boolean not null default false,   -- ocultada pela moderação
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index reviews_game_idx on public.reviews (game_id, created_at desc);
create index reviews_user_idx on public.reviews (user_id, created_at desc);
create trigger reviews_updated before update on public.reviews
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Listas
-- ---------------------------------------------------------------------
create table public.lists (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  title       text not null check (char_length(title) between 1 and 100),
  description text check (char_length(description) <= 2000),
  is_public   boolean not null default true,
  is_ranked   boolean not null default false,
  cover_url   text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index lists_user_idx on public.lists (user_id);
create trigger lists_updated before update on public.lists
  for each row execute function public.set_updated_at();

create table public.list_items (
  list_id  bigint not null references public.lists(id) on delete cascade,
  game_id  bigint not null references public.games(id) on delete cascade,
  position integer not null check (position >= 0),
  note     text check (char_length(note) <= 500),
  added_at timestamptz not null default now(),
  primary key (list_id, game_id)
);
create index list_items_order_idx on public.list_items (list_id, position);

-- ---------------------------------------------------------------------
-- Comentários e curtidas (FKs reais: exatamente um alvo por linha)
-- ---------------------------------------------------------------------
create table public.comments (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  review_id  bigint references public.reviews(id) on delete cascade,
  list_id    bigint references public.lists(id)   on delete cascade,
  parent_id  bigint references public.comments(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 2000),
  is_hidden  boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (num_nonnulls(review_id, list_id) = 1)
);
create index comments_review_idx on public.comments (review_id, created_at);
create index comments_list_idx   on public.comments (list_id, created_at);
create index comments_parent_idx on public.comments (parent_id);
create trigger comments_updated before update on public.comments
  for each row execute function public.set_updated_at();

create table public.likes (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  review_id  bigint references public.reviews(id)  on delete cascade,
  list_id    bigint references public.lists(id)    on delete cascade,
  comment_id bigint references public.comments(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (num_nonnulls(review_id, list_id, comment_id) = 1)
);
create unique index likes_review_uq  on public.likes (user_id, review_id)  where review_id  is not null;
create unique index likes_list_uq    on public.likes (user_id, list_id)    where list_id    is not null;
create unique index likes_comment_uq on public.likes (user_id, comment_id) where comment_id is not null;
create index likes_review_idx  on public.likes (review_id)  where review_id  is not null;
create index likes_list_idx    on public.likes (list_id)    where list_id    is not null;
create index likes_comment_idx on public.likes (comment_id) where comment_id is not null;

-- ---------------------------------------------------------------------
-- Diário gamer (permite várias entradas por jogo = rejogadas)
-- ---------------------------------------------------------------------
create table public.diary_entries (
  id                 bigint generated always as identity primary key,
  user_id            uuid   not null references public.profiles(id) on delete cascade,
  game_id            bigint not null references public.games(id)    on delete cascade,
  platform_id        integer references public.platforms(id),
  started_on         date,
  finished_on        date,
  hours_played       numeric(7,1) check (hours_played >= 0),
  rating             numeric(2,1) check (rating between 0.5 and 5.0 and (rating * 2) = floor(rating * 2)),
  difficulty         text,
  progress           smallint not null default 0 check (progress between 0 and 100),
  playthrough_number integer  not null default 1 check (playthrough_number >= 1),
  is_replay          boolean  not null default false,
  experience         text check (char_length(experience) <= 5000),
  notes              text check (char_length(notes) <= 5000),
  screenshots        text[] not null default '{}' check (cardinality(screenshots) <= 6),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (finished_on is null or started_on is null or finished_on >= started_on)
);
create index diary_user_date_idx on public.diary_entries (user_id, coalesce(finished_on, started_on) desc);
create index diary_game_idx      on public.diary_entries (game_id);
create trigger diary_updated before update on public.diary_entries
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Atividades (alimentam o feed) e notificações
-- ---------------------------------------------------------------------
create table public.activities (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  type       activity_type not null,
  game_id    bigint references public.games(id)   on delete cascade,
  review_id  bigint references public.reviews(id) on delete cascade,
  list_id    bigint references public.lists(id)   on delete cascade,
  meta       jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index activities_user_idx    on public.activities (user_id, created_at desc);
create index activities_created_idx on public.activities (created_at desc);

create table public.notifications (
  id           bigint generated always as identity primary key,
  user_id      uuid not null references public.profiles(id) on delete cascade, -- destinatário
  actor_id     uuid not null references public.profiles(id) on delete cascade,
  type         notif_type not null,
  review_id    bigint references public.reviews(id)  on delete cascade,
  list_id      bigint references public.lists(id)    on delete cascade,
  comment_id   bigint references public.comments(id) on delete cascade,
  read_at      timestamptz,
  created_at   timestamptz not null default now(),
  check (user_id <> actor_id)
);
create index notifications_user_idx on public.notifications (user_id, created_at desc);
create index notifications_unread_idx on public.notifications (user_id) where read_at is null;

-- ---------------------------------------------------------------------
-- Denúncias
-- ---------------------------------------------------------------------
create table public.reports (
  id          bigint generated always as identity primary key,
  reporter_id uuid not null references public.profiles(id) on delete cascade,
  review_id   bigint references public.reviews(id)  on delete cascade,
  comment_id  bigint references public.comments(id) on delete cascade,
  list_id     bigint references public.lists(id)    on delete cascade,
  profile_id  uuid   references public.profiles(id) on delete cascade,
  reason      report_reason not null,
  details     text check (char_length(details) <= 1000),
  status      report_status not null default 'open',
  resolved_by uuid references public.profiles(id),
  created_at  timestamptz not null default now(),
  check (num_nonnulls(review_id, comment_id, list_id, profile_id) = 1)
);
create index reports_status_idx on public.reports (status, created_at);

-- ---------------------------------------------------------------------
-- Views de estatísticas da comunidade
-- ---------------------------------------------------------------------
create view public.game_stats with (security_invoker = false) as
select
  g.id as game_id,
  count(r.id)                          as ratings_count,
  round(avg(r.overall), 2)             as avg_rating,
  count(*) filter (where r.overall = 0.5) as r05,
  count(*) filter (where r.overall = 1.0) as r10,
  count(*) filter (where r.overall = 1.5) as r15,
  count(*) filter (where r.overall = 2.0) as r20,
  count(*) filter (where r.overall = 2.5) as r25,
  count(*) filter (where r.overall = 3.0) as r30,
  count(*) filter (where r.overall = 3.5) as r35,
  count(*) filter (where r.overall = 4.0) as r40,
  count(*) filter (where r.overall = 4.5) as r45,
  count(*) filter (where r.overall = 5.0) as r50,
  (select count(*) from public.game_logs l where l.game_id = g.id) as logged_count
from public.games g
left join public.ratings r on r.game_id = g.id
group by g.id;

create view public.review_counts with (security_invoker = false) as
select r.id as review_id,
       (select count(*) from public.likes    l where l.review_id = r.id) as likes_count,
       (select count(*) from public.comments c where c.review_id = r.id and not c.is_hidden) as comments_count
from public.reviews r;

grant select on public.game_stats, public.review_counts to anon, authenticated;

-- ---------------------------------------------------------------------
-- Triggers de atividade e notificações
-- ---------------------------------------------------------------------
create or replace function public.log_review_activity()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.activities (user_id, type, game_id, review_id, meta)
  values (new.user_id, 'reviewed', new.game_id, new.id, jsonb_build_object('rating', new.rating));
  return new;
end $$;
create trigger reviews_activity after insert on public.reviews
  for each row execute function public.log_review_activity();

create or replace function public.log_rating_activity()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.activities (user_id, type, game_id, meta)
  values (new.user_id, 'rated', new.game_id, jsonb_build_object('rating', new.overall));
  return new;
end $$;
create trigger ratings_activity after insert on public.ratings
  for each row execute function public.log_rating_activity();

create or replace function public.log_game_log_activity()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (tg_op = 'INSERT' or old.status is distinct from new.status) and new.status = 'completed' then
    insert into public.activities (user_id, type, game_id) values (new.user_id, 'completed', new.game_id);
  end if;
  if (tg_op = 'INSERT' or old.is_platinum is distinct from new.is_platinum) and new.is_platinum then
    insert into public.activities (user_id, type, game_id) values (new.user_id, 'platinum', new.game_id);
  end if;
  if (tg_op = 'INSERT' or old.is_favorite is distinct from new.is_favorite) and new.is_favorite then
    insert into public.activities (user_id, type, game_id) values (new.user_id, 'favorited', new.game_id);
  end if;
  return new;
end $$;
create trigger game_logs_activity after insert or update on public.game_logs
  for each row execute function public.log_game_log_activity();

create or replace function public.notify_follow()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, actor_id, type)
  values (new.following_id, new.follower_id, 'follow');
  return new;
end $$;
create trigger follows_notify after insert on public.follows
  for each row execute function public.notify_follow();

create or replace function public.notify_like()
returns trigger language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  if new.review_id is not null then
    select user_id into owner from public.reviews  where id = new.review_id;
    if owner <> new.user_id then
      insert into public.notifications (user_id, actor_id, type, review_id)
      values (owner, new.user_id, 'like_review', new.review_id);
    end if;
  elsif new.list_id is not null then
    select user_id into owner from public.lists    where id = new.list_id;
    if owner <> new.user_id then
      insert into public.notifications (user_id, actor_id, type, list_id)
      values (owner, new.user_id, 'like_list', new.list_id);
    end if;
  else
    select user_id into owner from public.comments where id = new.comment_id;
    if owner <> new.user_id then
      insert into public.notifications (user_id, actor_id, type, comment_id)
      values (owner, new.user_id, 'like_comment', new.comment_id);
    end if;
  end if;
  return new;
end $$;
create trigger likes_notify after insert on public.likes
  for each row execute function public.notify_like();

create or replace function public.notify_comment()
returns trigger language plpgsql security definer set search_path = public as $$
declare owner uuid; parent_owner uuid;
begin
  if new.parent_id is not null then
    select user_id into parent_owner from public.comments where id = new.parent_id;
    if parent_owner <> new.user_id then
      insert into public.notifications (user_id, actor_id, type, review_id, list_id, comment_id)
      values (parent_owner, new.user_id, 'reply', new.review_id, new.list_id, new.id);
    end if;
  end if;
  if new.review_id is not null then
    select user_id into owner from public.reviews where id = new.review_id;
  else
    select user_id into owner from public.lists   where id = new.list_id;
  end if;
  if owner <> new.user_id and owner is distinct from parent_owner then
    insert into public.notifications (user_id, actor_id, type, review_id, list_id, comment_id)
    values (owner, new.user_id, 'comment', new.review_id, new.list_id, new.id);
  end if;
  return new;
end $$;
create trigger comments_notify after insert on public.comments
  for each row execute function public.notify_comment();

-- ---------------------------------------------------------------------
-- Rate limiting simples no banco (anti-spam): máx. N inserts por janela
-- (complementa o rate limit de borda/middleware)
-- ---------------------------------------------------------------------
create or replace function public.enforce_rate_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  max_per_hour int := tg_argv[0]::int;
  recent int;
begin
  execute format(
    'select count(*) from public.%I where user_id = $1 and created_at > now() - interval ''1 hour''',
    tg_table_name) into recent using new.user_id;
  if recent >= max_per_hour then
    raise exception 'rate_limit_exceeded' using errcode = 'P0001';
  end if;
  return new;
end $$;

create trigger reviews_rate_limit  before insert on public.reviews
  for each row execute function public.enforce_rate_limit(20);
create trigger comments_rate_limit before insert on public.comments
  for each row execute function public.enforce_rate_limit(60);

-- =====================================================================
-- ROW LEVEL SECURITY
-- =====================================================================
alter table public.platforms      enable row level security;
alter table public.genres         enable row level security;
alter table public.games          enable row level security;
alter table public.game_genres    enable row level security;
alter table public.game_platforms enable row level security;
alter table public.profiles       enable row level security;
alter table public.follows        enable row level security;
alter table public.blocks         enable row level security;
alter table public.game_logs      enable row level security;
alter table public.ratings        enable row level security;
alter table public.reviews        enable row level security;
alter table public.lists          enable row level security;
alter table public.list_items     enable row level security;
alter table public.comments       enable row level security;
alter table public.likes          enable row level security;
alter table public.diary_entries  enable row level security;
alter table public.activities     enable row level security;
alter table public.notifications  enable row level security;
alter table public.reports        enable row level security;

-- Catálogo: leitura pública. Escrita SOMENTE via service_role (servidor),
-- que ignora RLS — nenhuma policy de insert/update para usuários.
create policy "catalog read" on public.platforms      for select using (true);
create policy "catalog read" on public.genres         for select using (true);
create policy "catalog read" on public.games          for select using (true);
create policy "catalog read" on public.game_genres    for select using (true);
create policy "catalog read" on public.game_platforms for select using (true);

-- Perfis
create policy "profiles read" on public.profiles for select
  using (not public.is_blocked(id, auth.uid()));
create policy "profiles update own" on public.profiles for update
  using (id = auth.uid())
  with check (id = auth.uid() and role = (select role from public.profiles where id = auth.uid()));
-- insert: apenas pelo trigger handle_new_user; delete: via cascade ao excluir auth.users

-- Follows
create policy "follows read" on public.follows for select using (true);
create policy "follows insert" on public.follows for insert
  with check (follower_id = auth.uid() and not public.is_blocked(follower_id, following_id));
create policy "follows delete" on public.follows for delete using (follower_id = auth.uid());

-- Blocks (privado)
create policy "blocks read own"   on public.blocks for select using (blocker_id = auth.uid());
create policy "blocks insert own" on public.blocks for insert with check (blocker_id = auth.uid());
create policy "blocks delete own" on public.blocks for delete using (blocker_id = auth.uid());

-- Biblioteca (respeita privacidade)
create policy "game_logs read" on public.game_logs for select
  using (public.can_view(user_id, 'library'));
create policy "game_logs write own" on public.game_logs for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Avaliações: notas são públicas (compõem a média da comunidade)
create policy "ratings read" on public.ratings for select
  using (not public.is_blocked(user_id, auth.uid()));
create policy "ratings write own" on public.ratings for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Reviews
create policy "reviews read" on public.reviews for select
  using ((not is_hidden and not public.is_blocked(user_id, auth.uid()))
         or user_id = auth.uid() or public.is_staff());
create policy "reviews insert own" on public.reviews for insert
  with check (user_id = auth.uid());
create policy "reviews update own" on public.reviews for update
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and is_hidden = (select r.is_hidden from public.reviews r where r.id = reviews.id));
create policy "reviews delete own" on public.reviews for delete
  using (user_id = auth.uid() or public.is_staff());
create policy "reviews moderate" on public.reviews for update using (public.is_staff());

-- Listas
create policy "lists read" on public.lists for select
  using ((is_public and public.can_view(user_id, 'lists')) or user_id = auth.uid());
create policy "lists write own" on public.lists for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

create policy "list_items read" on public.list_items for select
  using (exists (select 1 from public.lists l where l.id = list_id
                 and ((l.is_public and public.can_view(l.user_id, 'lists')) or l.user_id = auth.uid())));
create policy "list_items write own" on public.list_items for all
  using (exists (select 1 from public.lists l where l.id = list_id and l.user_id = auth.uid()))
  with check (exists (select 1 from public.lists l where l.id = list_id and l.user_id = auth.uid()));

-- Comentários
create policy "comments read" on public.comments for select
  using ((not is_hidden and not public.is_blocked(user_id, auth.uid()))
         or user_id = auth.uid() or public.is_staff());
create policy "comments insert" on public.comments for insert
  with check (user_id = auth.uid());
create policy "comments update own" on public.comments for update
  using (user_id = auth.uid()) with check (user_id = auth.uid() and is_hidden = false);
create policy "comments delete own" on public.comments for delete
  using (user_id = auth.uid() or public.is_staff());
create policy "comments moderate" on public.comments for update using (public.is_staff());

-- Curtidas
create policy "likes read" on public.likes for select using (true);
create policy "likes insert own" on public.likes for insert with check (user_id = auth.uid());
create policy "likes delete own" on public.likes for delete using (user_id = auth.uid());

-- Diário
create policy "diary read" on public.diary_entries for select
  using (public.can_view(user_id, 'diary'));
create policy "diary write own" on public.diary_entries for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Atividades (somente leitura para clientes; escritas via triggers security definer)
create policy "activities read" on public.activities for select
  using (public.can_view(user_id, 'activity'));

-- Notificações (do próprio destinatário)
create policy "notifications read own"   on public.notifications for select using (user_id = auth.uid());
create policy "notifications update own" on public.notifications for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "notifications delete own" on public.notifications for delete using (user_id = auth.uid());

-- Denúncias
create policy "reports insert" on public.reports for insert with check (reporter_id = auth.uid());
create policy "reports read own or staff" on public.reports for select
  using (reporter_id = auth.uid() or public.is_staff());
create policy "reports staff update" on public.reports for update using (public.is_staff());

-- =====================================================================
-- STORAGE (buckets: avatars, banners, diary) — rode após criar os buckets
-- no painel ou via os inserts abaixo.
-- Convenção de caminho: <bucket>/<user_id>/<arquivo>
-- =====================================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('avatars', 'avatars', true,  2097152, array['image/jpeg','image/png','image/webp']),
  ('banners', 'banners', true,  5242880, array['image/jpeg','image/png','image/webp']),
  ('diary',   'diary',   false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

create policy "public read avatars/banners" on storage.objects for select
  using (bucket_id in ('avatars', 'banners'));
create policy "owner write avatars/banners/diary" on storage.objects for insert to authenticated
  with check (bucket_id in ('avatars','banners','diary')
              and (storage.foldername(name))[1] = auth.uid()::text);
create policy "owner update own files" on storage.objects for update to authenticated
  using (bucket_id in ('avatars','banners','diary') and (storage.foldername(name))[1] = auth.uid()::text);
create policy "owner delete own files" on storage.objects for delete to authenticated
  using (bucket_id in ('avatars','banners','diary') and (storage.foldername(name))[1] = auth.uid()::text);
create policy "owner read diary" on storage.objects for select to authenticated
  using (bucket_id = 'diary' and (storage.foldername(name))[1] = auth.uid()::text);
