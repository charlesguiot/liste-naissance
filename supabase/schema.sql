-- Liste de naissance : schéma Supabase
-- Tout passe par des fonctions (RPC). Les tables ne sont pas lisibles directement
-- par le public, sauf les articles visibles.

create extension if not exists pgcrypto with schema extensions;

-- Articles de la liste
create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  brand text,
  description text,
  image_url text,
  url text,
  price_cents integer not null check (price_cents >= 0),
  partial boolean not null default false,   -- participation partielle autorisée
  position integer not null default 0,
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);

-- Dons déclarés par les invités
create table if not exists public.gifts (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  name text not null,
  message text,
  method text not null check (method in ('wero','virement')),
  total_cents integer not null check (total_cents > 0),
  status text not null default 'declare' check (status in ('declare','recu','non_recu'))
);

-- Lignes d'un don : un article (item_id) ou la participation libre (item_id null)
create table if not exists public.gift_lines (
  id uuid primary key default gen_random_uuid(),
  gift_id uuid not null references public.gifts(id) on delete cascade,
  item_id uuid references public.items(id) on delete set null,
  item_title text,
  amount_cents integer not null check (amount_cents > 0)
);
create index if not exists gift_lines_gift_id_idx on public.gift_lines(gift_id);
create index if not exists gift_lines_item_id_idx on public.gift_lines(item_id);

-- Réglages privés (une seule ligne)
create table if not exists public.settings (
  id integer primary key default 1 check (id = 1),
  guest_code_hash text,
  admin_hash text,
  holder text,
  iban text,
  bic text,
  wero_phone text,
  wero_name text,
  thanks_text text
);
insert into public.settings (id) values (1) on conflict do nothing;

-- Tentatives de code (frein contre les essais en masse)
create table if not exists public.attempts (
  at timestamptz not null default now(),
  kind text not null
);

alter table public.items enable row level security;
alter table public.gifts enable row level security;
alter table public.gift_lines enable row level security;
alter table public.settings enable row level security;
alter table public.attempts enable row level security;
-- Aucune policy : aucune lecture ni écriture directe. Tout passe par les fonctions ci-dessous.
revoke all on public.items, public.gifts, public.gift_lines, public.settings, public.attempts from anon, authenticated;

-- ---------- Outils internes ----------

create or replace function public._throttle(p_kind text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from attempts where at < now() - interval '1 hour';
  if (select count(*) from attempts where kind = p_kind and at > now() - interval '10 minutes') >= 50 then
    raise exception 'trop_de_tentatives';
  end if;
end $$;

-- Renvoie false (et note l'échec) si le code est faux. Ne lève pas d'erreur,
-- pour que la tentative notée ne soit pas annulée.
create or replace function public._check_guest(p_code text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare h text;
begin
  select guest_code_hash into h from settings where id = 1;
  if h is null then return false; end if;
  perform _throttle('guest');
  if crypt(lower(trim(coalesce(p_code,''))), h) <> h then
    insert into attempts(kind) values ('guest');
    return false;
  end if;
  return true;
end $$;

create or replace function public._check_admin(p_pw text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare h text;
begin
  select admin_hash into h from settings where id = 1;
  perform _throttle('admin');
  if h is null or crypt(coalesce(p_pw,''), h) <> h then
    insert into attempts(kind) values ('admin');
    return false;
  end if;
  return true;
end $$;

-- Pour les fonctions admin : erreur (après une pause) si le mot de passe est faux
create or replace function public._require_admin(p_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not _check_admin(p_pw) then
    perform pg_sleep(1);
    raise exception 'mot_de_passe_invalide';
  end if;
end $$;

-- ---------- Public ----------

-- Liste des articles visibles avec le montant déjà financé (code invités requis)
create or replace function public.list_items(p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  return coalesce((select json_agg(x) from (
    select i.id, i.title, i.brand, i.description, i.image_url, i.url, i.price_cents, i.partial,
           coalesce((select sum(l.amount_cents) from gift_lines l join gifts g on g.id = l.gift_id
                     where l.item_id = i.id and g.status <> 'non_recu'), 0)::integer as funded_cents
    from items i where not i.hidden
    order by i.position, i.created_at) x), '[]'::json);
end $$;

-- Coordonnées de paiement, seulement avec le bon code
create or replace function public.reveal_payment(p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s settings;
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  select * into s from settings where id = 1;
  return json_build_object('holder', s.holder, 'iban', s.iban, 'bic', s.bic,
                           'wero_phone', s.wero_phone, 'wero_name', s.wero_name);
end $$;

-- Déclaration d'un don. p_lines = [{"item_id": "...", "amount_cents": 1234}, {"item_id": null, "amount_cents": 5000}]
create or replace function public.declare_gift(p_code text, p_name text, p_message text, p_method text, p_lines json)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare g_id uuid; l json; total integer := 0; amt integer; it items; s settings;
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  if p_method not in ('wero','virement') then raise exception 'methode_invalide'; end if;
  if length(trim(coalesce(p_name,''))) = 0 then raise exception 'prenom_requis'; end if;
  if json_array_length(p_lines) = 0 or json_array_length(p_lines) > 50 then raise exception 'panier_invalide'; end if;
  insert into gifts(name, message, method, total_cents)
    values (left(trim(p_name), 80), left(nullif(trim(coalesce(p_message,'')),''), 1000), p_method, 1)
    returning id into g_id;
  for l in select * from json_array_elements(p_lines) loop
    amt := (l->>'amount_cents')::integer;
    if amt is null or amt <= 0 or amt > 1000000 then raise exception 'montant_invalide'; end if;
    if l->>'item_id' is not null then
      select * into it from items where id = (l->>'item_id')::uuid and not hidden;
      if not found then raise exception 'article_introuvable'; end if;
      insert into gift_lines(gift_id, item_id, item_title, amount_cents) values (g_id, it.id, it.title, amt);
    else
      insert into gift_lines(gift_id, item_id, item_title, amount_cents) values (g_id, null, 'Participation libre', amt);
    end if;
    total := total + amt;
  end loop;
  update gifts set total_cents = total where id = g_id;
  select * into s from settings where id = 1;
  return json_build_object('id', g_id, 'total_cents', total, 'thanks_text', s.thanks_text);
end $$;

-- ---------- Admin ----------

create or replace function public.admin_login(p_pw text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin return _check_admin(p_pw); end $$;

create or replace function public.admin_items(p_pw text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require_admin(p_pw);
  return coalesce((select json_agg(x order by x.position, x.created_at) from (
    select i.*, coalesce((select sum(l.amount_cents) from gift_lines l join gifts g on g.id = l.gift_id
             where l.item_id = i.id and g.status <> 'non_recu'), 0)::integer as funded_cents
    from items i) x), '[]'::json);
end $$;

create or replace function public.admin_save_item(p_pw text, p_item json)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare v_id uuid;
begin
  perform _require_admin(p_pw);
  if nullif(p_item->>'id','') is null then
    insert into items(title, brand, description, image_url, url, price_cents, partial, hidden, position)
    values (p_item->>'title', p_item->>'brand', p_item->>'description', p_item->>'image_url', p_item->>'url',
            (p_item->>'price_cents')::integer, coalesce((p_item->>'partial')::boolean,false),
            coalesce((p_item->>'hidden')::boolean,false),
            coalesce((select max(position)+1 from items), 0))
    returning id into v_id;
  else
    update items set title = p_item->>'title', brand = p_item->>'brand', description = p_item->>'description',
      image_url = p_item->>'image_url', url = p_item->>'url', price_cents = (p_item->>'price_cents')::integer,
      partial = coalesce((p_item->>'partial')::boolean,false), hidden = coalesce((p_item->>'hidden')::boolean,false)
    where id = (p_item->>'id')::uuid returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.admin_delete_item(p_pw text, p_id uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin perform _require_admin(p_pw); delete from items where id = p_id; end $$;

create or replace function public.admin_reorder(p_pw text, p_ids uuid[])
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require_admin(p_pw);
  update items set position = array_position(p_ids, id) where id = any(p_ids);
end $$;

create or replace function public.admin_gifts(p_pw text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require_admin(p_pw);
  return coalesce((select json_agg(x order by x.created_at desc) from (
    select g.*, (select json_agg(json_build_object('item_id', l.item_id, 'title', l.item_title, 'amount_cents', l.amount_cents))
                 from gift_lines l where l.gift_id = g.id) as lines
    from gifts g) x), '[]'::json);
end $$;

create or replace function public.admin_set_status(p_pw text, p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin perform _require_admin(p_pw); update gifts set status = p_status where id = p_id; end $$;

create or replace function public.admin_delete_gift(p_pw text, p_id uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin perform _require_admin(p_pw); delete from gifts where id = p_id; end $$;

create or replace function public.admin_get_settings(p_pw text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s settings;
begin
  perform _require_admin(p_pw);
  select * into s from settings where id = 1;
  return json_build_object('holder', s.holder, 'iban', s.iban, 'bic', s.bic, 'wero_phone', s.wero_phone,
    'wero_name', s.wero_name, 'thanks_text', s.thanks_text, 'has_guest_code', s.guest_code_hash is not null);
end $$;

-- p_new_code / p_new_pw : laisser vide pour ne pas changer
create or replace function public.admin_save_settings(p_pw text, p_s json, p_new_code text, p_new_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require_admin(p_pw);
  update settings set holder = p_s->>'holder', iban = p_s->>'iban', bic = p_s->>'bic',
    wero_phone = p_s->>'wero_phone', wero_name = p_s->>'wero_name', thanks_text = p_s->>'thanks_text'
  where id = 1;
  if length(trim(coalesce(p_new_code,''))) > 0 then
    update settings set guest_code_hash = crypt(lower(trim(p_new_code)), gen_salt('bf')) where id = 1;
  end if;
  if length(coalesce(p_new_pw,'')) > 0 then
    if length(p_new_pw) < 8 then raise exception 'mot_de_passe_trop_court'; end if;
    update settings set admin_hash = crypt(p_new_pw, gen_salt('bf')) where id = 1;
  end if;
end $$;

-- Signe de vie : chaque ouverture du site (et une tâche GitHub planifiée) écrit ici,
-- pour que Supabase ne mette pas la base en pause après 7 jours sans activité.
create table if not exists public.heartbeat (
  day date primary key default current_date,
  hits integer not null default 0
);
alter table public.heartbeat enable row level security;
revoke all on public.heartbeat from anon, authenticated;

create or replace function public.ping()
returns void language sql security definer set search_path = public as $$
  insert into heartbeat(day, hits) values (current_date, 1)
  on conflict (day) do update set hits = heartbeat.hits + 1;
  delete from heartbeat where day < current_date - 90;
$$;

-- Droits : seules les fonctions publiques sont appelables
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.ping(), public.list_items(text), public.reveal_payment(text),
  public.declare_gift(text,text,text,text,json), public.admin_login(text), public.admin_items(text),
  public.admin_save_item(text,json), public.admin_delete_item(text,uuid), public.admin_reorder(text,uuid[]),
  public.admin_gifts(text), public.admin_set_status(text,uuid,text), public.admin_delete_gift(text,uuid),
  public.admin_get_settings(text), public.admin_save_settings(text,json,text,text)
  to anon, authenticated;

-- ---------- Ajouts : QR Wero et jeu des biberons ----------
alter table public.settings add column if not exists wero_qr text;

create or replace function public.reveal_payment(p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s settings;
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  select * into s from settings where id = 1;
  return json_build_object('holder', s.holder, 'iban', s.iban, 'bic', s.bic,
                           'wero_phone', s.wero_phone, 'wero_name', s.wero_name, 'wero_qr', s.wero_qr);
end $$;

create or replace function public.admin_get_settings(p_pw text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s settings;
begin
  perform _require_admin(p_pw);
  select * into s from settings where id = 1;
  return json_build_object('holder', s.holder, 'iban', s.iban, 'bic', s.bic, 'wero_phone', s.wero_phone,
    'wero_name', s.wero_name, 'wero_qr', s.wero_qr, 'thanks_text', s.thanks_text, 'has_guest_code', s.guest_code_hash is not null);
end $$;

create or replace function public.admin_save_settings(p_pw text, p_s json, p_new_code text, p_new_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require_admin(p_pw);
  if length(coalesce(p_s->>'wero_qr','')) > 300000 then raise exception 'image_trop_lourde'; end if;
  update settings set holder = p_s->>'holder', iban = p_s->>'iban', bic = p_s->>'bic',
    wero_phone = p_s->>'wero_phone', wero_name = p_s->>'wero_name', thanks_text = p_s->>'thanks_text',
    wero_qr = nullif(p_s->>'wero_qr','')
  where id = 1;
  if length(trim(coalesce(p_new_code,''))) > 0 then
    update settings set guest_code_hash = crypt(lower(trim(p_new_code)), gen_salt('bf')) where id = 1;
  end if;
  if length(coalesce(p_new_pw,'')) > 0 then
    if length(p_new_pw) < 8 then raise exception 'mot_de_passe_trop_court'; end if;
    update settings set admin_hash = crypt(p_new_pw, gen_salt('bf')) where id = 1;
  end if;
end $$;

-- Jeu des biberons : classement
create table if not exists public.scores (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  name text not null,
  score integer not null check (score between 0 and 300)
);
alter table public.scores enable row level security;
revoke all on public.scores from anon, authenticated;

create or replace function public.submit_score(p_code text, p_name text, p_score integer)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  if length(trim(coalesce(p_name,''))) = 0 or p_score is null or p_score < 0 or p_score > 300 then raise exception 'score_invalide'; end if;
  insert into scores(name, score) values (left(trim(p_name), 30), p_score);
  return top_scores(p_code);
end $$;

create or replace function public.top_scores(p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if not _check_guest(p_code) then return json_build_object('error', 'code_invalide'); end if;
  return coalesce((select json_agg(x) from (select name, score from scores order by score desc, created_at asc limit 15) x), '[]'::json);
end $$;

create or replace function public.admin_delete_score(p_pw text, p_name text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin perform _require_admin(p_pw); delete from scores where name = p_name; end $$;

revoke execute on function public.submit_score(text,text,integer), public.top_scores(text), public.admin_delete_score(text,text) from public;
grant execute on function public.submit_score(text,text,integer), public.top_scores(text), public.admin_delete_score(text,text) to anon, authenticated;
