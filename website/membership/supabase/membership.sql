-- Vesta 永久会员。在 Supabase SQL Editor 里整段执行。
-- 只增加字段和表，不删除 profiles 里已有的昵称、头像和生日，也不改 auth.users。
-- 用户自己的请求改不了会员字段。只有带 vesta.membership_write 的服务函数能写。

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  username text,
  avatar_url text,
  birthday date
);

alter table public.profiles
  add column if not exists is_lifetime_vip boolean not null default false,
  add column if not exists membership_type text not null default 'none',
  add column if not exists vip_activated_at timestamptz;

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  stripe_session_id text not null unique,
  stripe_event_id text,
  stripe_payment_intent_id text,
  user_id uuid not null references auth.users (id) on delete cascade,
  amount_total integer,
  currency text,
  payment_status text not null,
  paid_at timestamptz,
  refunded_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists orders_payment_intent_idx
  on public.orders (stripe_payment_intent_id);

create index if not exists orders_user_idx
  on public.orders (user_id, payment_status);

create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  title text not null,
  category text not null,
  body text not null,
  is_read boolean not null default false,
  priority text not null default 'high',
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists notifications_user_created_idx
  on public.notifications (user_id, created_at desc);

create table if not exists public.processed_stripe_events (
  event_id text primary key,
  session_id text,
  event_type text not null,
  processed_at timestamptz not null default now()
);

create table if not exists public.pending_activations (
  id uuid primary key default gen_random_uuid(),
  stripe_event_id text not null unique,
  stripe_session_id text,
  email text,
  amount_total integer,
  currency text,
  reason text not null,
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create or replace function public.find_user_id_by_email(lookup text)
returns uuid
language sql
stable
security definer
set search_path = auth, public
as $$
  select id
  from auth.users
  where lookup is not null
    and lower(email) = lower(btrim(lookup))
  limit 1;
$$;

revoke all on function public.find_user_id_by_email(text) from public, anon, authenticated;
grant execute on function public.find_user_id_by_email(text) to service_role;

create or replace function public.protect_membership_columns()
returns trigger
language plpgsql
as $$
begin
  if coalesce(current_setting('vesta.membership_write', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.is_lifetime_vip := false;
    new.membership_type := 'none';
    new.vip_activated_at := null;
  else
    new.is_lifetime_vip := old.is_lifetime_vip;
    new.membership_type := old.membership_type;
    new.vip_activated_at := old.vip_activated_at;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_protect_membership on public.profiles;
create trigger profiles_protect_membership
  before insert or update on public.profiles
  for each row execute function public.protect_membership_columns();

create or replace function public.protect_notification_content()
returns trigger
language plpgsql
as $$
begin
  if coalesce(current_setting('vesta.membership_write', true), '') = 'on' then
    return new;
  end if;
  new.user_id := old.user_id;
  new.title := old.title;
  new.category := old.category;
  new.body := old.body;
  new.priority := old.priority;
  new.metadata := old.metadata;
  new.created_at := old.created_at;
  return new;
end;
$$;

drop trigger if exists notifications_protect_content on public.notifications;
create trigger notifications_protect_content
  before update on public.notifications
  for each row execute function public.protect_notification_content();

create or replace function public.activate_lifetime_membership(
  p_event_id text,
  p_session_id text,
  p_user_id uuid,
  p_email text,
  p_amount integer,
  p_currency text,
  p_payment_intent text,
  p_paid_at timestamptz
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  event_inserted integer := 0;
  session_inserted integer := 0;
  existing_paid boolean := false;
begin
  if p_user_id is null or p_event_id is null or btrim(p_event_id) = '' or p_session_id is null or btrim(p_session_id) = '' then
    return jsonb_build_object('ok', false, 'error', 'missing_identity');
  end if;

  select exists (
    select 1 from public.orders
    where stripe_session_id = p_session_id and payment_status = 'paid'
  ) into existing_paid;

  insert into public.processed_stripe_events (event_id, session_id, event_type)
  values (p_event_id, p_session_id, 'checkout.session.completed')
  on conflict (event_id) do nothing;
  get diagnostics event_inserted = row_count;

  if event_inserted = 0 and existing_paid then
    return jsonb_build_object('ok', true, 'duplicate', true, 'activated', true);
  end if;

  perform set_config('vesta.membership_write', 'on', true);

  insert into public.profiles (id, username, is_lifetime_vip, membership_type, vip_activated_at)
  values (
    p_user_id,
    coalesce(nullif(split_part(coalesce(p_email, ''), '@', 1), ''), 'vesta'),
    true,
    'lifetime',
    p_paid_at
  )
  on conflict (id) do update
    set is_lifetime_vip = true,
        membership_type = 'lifetime',
        vip_activated_at = coalesce(public.profiles.vip_activated_at, excluded.vip_activated_at);

  insert into public.orders (
    stripe_session_id,
    stripe_event_id,
    stripe_payment_intent_id,
    user_id,
    amount_total,
    currency,
    payment_status,
    paid_at
  ) values (
    p_session_id,
    p_event_id,
    nullif(p_payment_intent, ''),
    p_user_id,
    p_amount,
    nullif(p_currency, ''),
    'paid',
    p_paid_at
  )
  on conflict (stripe_session_id) do update
    set payment_status = 'paid',
        stripe_payment_intent_id = coalesce(public.orders.stripe_payment_intent_id, excluded.stripe_payment_intent_id),
        paid_at = coalesce(public.orders.paid_at, excluded.paid_at)
    where public.orders.payment_status <> 'paid';
  get diagnostics session_inserted = row_count;

  if session_inserted > 0 then
    insert into public.notifications (user_id, title, category, body, is_read, priority, metadata)
    values (
      p_user_id,
      '永久会员已正式开通',
      'membership',
      '感谢你对 Vesta 的支持！你的账号已成功升级为【永久会员】，所有永久会员权益与 Steam 游戏导入/使用权限现已生效。',
      false,
      'high',
      jsonb_build_object(
        'sessionId', p_session_id,
        'plan', 'lifetime',
        'activatedAt', p_paid_at,
        'category', 'system',
        'email', p_email
      )
    );
  end if;

  return jsonb_build_object(
    'ok', true,
    'duplicate', event_inserted = 0 and session_inserted = 0,
    'activated', true,
    'userId', p_user_id
  );
end;
$$;

revoke all on function public.activate_lifetime_membership(text, text, uuid, text, integer, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.activate_lifetime_membership(text, text, uuid, text, integer, text, text, timestamptz) to service_role;

create or replace function public.record_pending_activation(
  p_event_id text,
  p_session_id text,
  p_email text,
  p_amount integer,
  p_currency text,
  p_reason text,
  p_payload jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  inserted integer := 0;
begin
  insert into public.processed_stripe_events (event_id, session_id, event_type)
  values (p_event_id, p_session_id, 'checkout.session.completed')
  on conflict (event_id) do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then
    return jsonb_build_object('ok', true, 'duplicate', true, 'pending', true);
  end if;

  insert into public.pending_activations (
    stripe_event_id, stripe_session_id, email, amount_total, currency, reason, payload
  ) values (
    p_event_id, p_session_id, nullif(p_email, ''), p_amount, nullif(p_currency, ''), p_reason, coalesce(p_payload, '{}'::jsonb)
  )
  on conflict (stripe_event_id) do nothing;

  return jsonb_build_object('ok', true, 'duplicate', false, 'pending', true);
end;
$$;

revoke all on function public.record_pending_activation(text, text, text, integer, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.record_pending_activation(text, text, text, integer, text, text, jsonb) to service_role;

create or replace function public.revoke_lifetime_for_refund(
  p_event_id text,
  p_payment_intent text,
  p_charge_id text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  inserted integer := 0;
  matched_user uuid;
  matched_session text;
  still_paid boolean := false;
begin
  insert into public.processed_stripe_events (event_id, session_id, event_type)
  values (p_event_id, nullif(p_charge_id, ''), 'charge.refunded')
  on conflict (event_id) do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;

  select user_id, stripe_session_id
    into matched_user, matched_session
  from public.orders
  where payment_status = 'paid'
    and (
      (p_payment_intent is not null and p_payment_intent <> '' and stripe_payment_intent_id = p_payment_intent)
    )
  order by paid_at desc nulls last
  limit 1;

  if matched_user is null then
    return jsonb_build_object('ok', true, 'matched', false);
  end if;

  perform set_config('vesta.membership_write', 'on', true);

  update public.orders
    set payment_status = 'refunded',
        refunded_at = now()
  where user_id = matched_user
    and payment_status = 'paid'
    and stripe_payment_intent_id = p_payment_intent;

  select exists (
    select 1 from public.orders
    where user_id = matched_user and payment_status = 'paid'
  ) into still_paid;

  if not still_paid then
    update public.profiles
      set is_lifetime_vip = false,
          membership_type = 'none'
    where id = matched_user;
  end if;

  insert into public.notifications (user_id, title, category, body, is_read, priority, metadata)
  values (
    matched_user,
    '退款导致会员权益已变更',
    'membership',
    '这笔付款已退款，永久会员权益已收回。如果这不是你本人的操作，请联系支持。',
    false,
    'high',
    jsonb_build_object(
      'sessionId', matched_session,
      'plan', 'lifetime',
      'category', 'system',
      'refunded', true,
      'chargeId', p_charge_id
    )
  );

  return jsonb_build_object('ok', true, 'matched', true, 'revoked', not still_paid, 'userId', matched_user);
end;
$$;

revoke all on function public.revoke_lifetime_for_refund(text, text, text) from public, anon, authenticated;
grant execute on function public.revoke_lifetime_for_refund(text, text, text) to service_role;

alter table public.orders enable row level security;
alter table public.notifications enable row level security;
alter table public.processed_stripe_events enable row level security;
alter table public.pending_activations enable row level security;
alter table public.profiles enable row level security;

drop policy if exists orders_select_own on public.orders;
create policy orders_select_own on public.orders
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists notifications_select_own on public.notifications;
create policy notifications_select_own on public.notifications
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists notifications_mark_read on public.notifications;
create policy notifications_mark_read on public.notifications
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

drop policy if exists profiles_select_own on public.profiles;
create policy profiles_select_own on public.profiles
  for select to authenticated
  using (id = auth.uid());

grant select on public.orders to authenticated;
grant select, update on public.notifications to authenticated;
grant select on public.profiles to authenticated;

-- 每账号最多绑定一台 Mac。用户不能自己改 machine_id，只能走下面的函数。
alter table public.profiles
  add column if not exists machine_id text,
  add column if not exists machine_bound_at timestamptz,
  add column if not exists machine_unbound_at timestamptz,
  add column if not exists last_self_unbind_at timestamptz;

create or replace function public.protect_membership_columns()
returns trigger
language plpgsql
as $$
begin
  if coalesce(current_setting('vesta.membership_write', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.is_lifetime_vip := false;
    new.membership_type := 'none';
    new.vip_activated_at := null;
    new.machine_id := null;
    new.machine_bound_at := null;
    new.machine_unbound_at := null;
    new.last_self_unbind_at := null;
  else
    new.is_lifetime_vip := old.is_lifetime_vip;
    new.membership_type := old.membership_type;
    new.vip_activated_at := old.vip_activated_at;
    new.machine_id := old.machine_id;
    new.machine_bound_at := old.machine_bound_at;
    new.machine_unbound_at := old.machine_unbound_at;
    new.last_self_unbind_at := old.last_self_unbind_at;
  end if;
  return new;
end;
$$;

create or replace function public.bind_machine_for_user(p_user_id uuid, p_machine_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  current_machine text;
begin
  if p_user_id is null or p_machine_id is null or length(btrim(p_machine_id)) < 8 or length(btrim(p_machine_id)) > 128 then
    return jsonb_build_object('ok', false, 'code', 'invalid_machine');
  end if;
  perform set_config('vesta.membership_write', 'on', true);
  insert into public.profiles (id, username)
  values (p_user_id, 'vesta')
  on conflict (id) do nothing;
  select machine_id into current_machine from public.profiles where id = p_user_id for update;
  if current_machine is null or btrim(current_machine) = '' then
    update public.profiles
      set machine_id = btrim(p_machine_id),
          machine_bound_at = now()
    where id = p_user_id;
    return jsonb_build_object('ok', true, 'bound', true, 'same', false);
  end if;
  if current_machine = btrim(p_machine_id) then
    return jsonb_build_object('ok', true, 'bound', true, 'same', true);
  end if;
  return jsonb_build_object('ok', false, 'code', 'other_machine');
end;
$$;

create or replace function public.self_unbind_machine(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  last_at timestamptz;
  retry_at timestamptz;
begin
  if p_user_id is null then
    return jsonb_build_object('ok', false, 'code', 'missing_user');
  end if;
  select last_self_unbind_at into last_at from public.profiles where id = p_user_id;
  if last_at is not null and last_at > now() - interval '30 days' then
    retry_at := last_at + interval '30 days';
    return jsonb_build_object('ok', false, 'code', 'cooldown', 'retryAt', retry_at);
  end if;
  perform set_config('vesta.membership_write', 'on', true);
  update public.profiles
    set machine_id = null,
        machine_unbound_at = now(),
        last_self_unbind_at = now()
  where id = p_user_id;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'missing_profile');
  end if;
  return jsonb_build_object('ok', true, 'unbound', true, 'unboundAt', now());
end;
$$;

create or replace function public.admin_clear_machine(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_user_id is null then
    return jsonb_build_object('ok', false, 'code', 'missing_user');
  end if;
  perform set_config('vesta.membership_write', 'on', true);
  update public.profiles
    set machine_id = null,
        machine_bound_at = null,
        machine_unbound_at = now(),
        last_self_unbind_at = null
  where id = p_user_id;
  return jsonb_build_object('ok', true, 'cleared', true);
end;
$$;

revoke all on function public.bind_machine_for_user(uuid, text) from public, anon, authenticated;
revoke all on function public.self_unbind_machine(uuid) from public, anon, authenticated;
revoke all on function public.admin_clear_machine(uuid) from public, anon, authenticated;
grant execute on function public.bind_machine_for_user(uuid, text) to service_role;
grant execute on function public.self_unbind_machine(uuid) to service_role;
grant execute on function public.admin_clear_machine(uuid) to service_role;
