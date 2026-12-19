-- TUM PA GUAY Waiter V1.0 — run once on EXISTING V9.1 Supabase, after backup.
-- No deletion/rewriting of historical sales; the existing POS files stay unchanged.
begin;
-- Fail atomically if the multi-device/VAT migrations are missing.
do $$ begin
 if to_regclass('public.pos_table_locks') is null or to_regclass('public.restaurant_settings') is null
 or to_regclass('public.admin_profiles') is null or to_regclass('public.orders') is null
 or to_regclass('public.order_items') is null or to_regclass('public.payments') is null
 or not exists(select 1 from pg_indexes where schemaname='public' and indexname='uq_orders_one_active_per_table')
 or not exists(select 1 from information_schema.columns where table_schema='public' and table_name='orders' and column_name='vat_mode')
 then raise exception 'Existing V9.1 POS migrations required'; end if;
end $$;
create table if not exists public.waiter_accounts (
 user_id uuid primary key references auth.users(id) on delete cascade,
 active boolean not null default true,
 created_at timestamptz not null default now()
);
-- A standalone immutable kitchen snapshot, independent of POS order_items replacement.
create table if not exists public.waiter_tickets (
 request_id uuid primary key,
 waiter_id uuid not null,
 order_id uuid not null,
 table_id uuid not null,
 table_number integer not null,
 items jsonb not null,
 saved_at timestamptz not null default clock_timestamp()
);
create index if not exists idx_waiter_tickets_user_date on public.waiter_tickets(waiter_id,saved_at desc);
alter table public.waiter_accounts enable row level security;
alter table public.waiter_tickets enable row level security;
revoke all on public.waiter_accounts,public.waiter_tickets from public,anon,authenticated;
-- Preserve existing owner/admin/staff permissions except for explicitly enrolled waiter accounts.
create or replace function public.is_active_admin() returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from public.admin_profiles a where a.user_id=auth.uid() and a.active and a.role in ('owner','admin','staff'))
 and not exists(select 1 from public.waiter_accounts w where w.user_id=auth.uid());
$$;
create or replace function public.waiter_access() returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from public.waiter_accounts w where w.user_id=auth.uid() and w.active);
$$;
-- Older V8.2 policy allowed any authenticated account to change restaurant settings.
drop policy if exists "authenticated can update restaurant settings" on public.restaurant_settings;
create policy "authenticated can update restaurant settings" on public.restaurant_settings for all to authenticated
 using(public.is_active_admin()) with check(public.is_active_admin());
-- Older reporting views may bypass underlying order RLS. Use invoker permissions.
do $$ begin
 if to_regclass('public.v_daily_sales') is not null then execute 'alter view public.v_daily_sales set (security_invoker=true)'; end if;
 if to_regclass('public.v_top_menu_sales') is not null then execute 'alter view public.v_top_menu_sales set (security_invoker=true)'; end if;
end $$;
-- Only the owner of a POS lock can release it; existing POS supplies both identifiers.
create or replace function public.release_pos_table_lock(p_table_id uuid,p_device_id text) returns boolean
language plpgsql security definer set search_path=public,pg_temp as $$ begin
 if auth.uid() is null or not public.is_active_admin() then return false; end if;
 delete from public.pos_table_locks where table_id=p_table_id and device_id=p_device_id and user_id=auth.uid();
 return true;
end $$;
-- Minimal read API: no payments, revenue, order totals or administrative controls.
create or replace function public.waiter_tables() returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if not public.waiter_access() then raise exception 'Not authorized'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'number',t.table_number,'status',coalesce(o.status,'free'),'locked',exists(select 1 from public.pos_table_locks l where l.table_id=t.id and l.expires_at>now())) order by t.table_number)
 from public.restaurant_tables t left join public.orders o on o.table_id=t.id and o.status in ('open','ready_to_pay') where t.active),'[]'::jsonb);
end $$;
create or replace function public.waiter_history() returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$ begin
 if not public.waiter_access() then raise exception 'Not authorized'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('request_id',x.request_id,'table_number',x.table_number,'items',x.items,'saved_at',x.saved_at) order by x.saved_at desc) from
 (select * from public.waiter_tickets where waiter_id=auth.uid() order by saved_at desc limit 100) x),'[]'::jsonb);
end $$;
create or replace function public.waiter_submit(p_request_id uuid,p_table_id uuid,p_items jsonb) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare
 t public.restaurant_tables%rowtype; o public.orders%rowtype; l public.pos_table_locks%rowtype;
 k public.waiter_tickets%rowtype; m public.menu_items%rowtype; r record;
 settings public.restaurant_settings%rowtype; v_items jsonb:='[]'::jsonb; v_sum numeric; v_net numeric;
 v_rate numeric; v_tax numeric; v_sub numeric; v_grand numeric; v_mode text; v_discount numeric;
 v_device text; v_uid uuid:=auth.uid();
begin
 if not public.waiter_access() then raise exception 'Not authorized'; end if;
 if p_request_id is null then raise exception 'Invalid request'; end if;
 -- Serialize retries including requests sent again after network loss.
 perform pg_advisory_xact_lock(hashtextextended(p_request_id::text, 0));
 select * into k from public.waiter_tickets where request_id=p_request_id;
 if found then
  if k.waiter_id<>v_uid then raise exception 'Invalid request'; end if;
  return jsonb_build_object('request_id',k.request_id,'table_number',k.table_number,'items',k.items,'saved_at',k.saved_at);
 end if;
 if p_table_id is null or p_items is null or jsonb_typeof(p_items)<>'array' then raise exception 'Invalid items'; end if;
 if jsonb_array_length(p_items) not between 1 and 200 then raise exception 'Invalid items'; end if;
 -- Serialize all waiter submissions and table moves for this hut.
 select * into t from public.restaurant_tables where id=p_table_id for update;
 if not found or not t.active then raise exception 'Table unavailable'; end if;
 v_device:='waiter-'||p_request_id::text;
 -- Use the same lock row as V9.1; do not interfere with an active cashier.
 insert into public.pos_table_locks(table_id,device_id,device_label,user_id,locked_at,expires_at)
 values(t.id,v_device,'Waiter',v_uid,clock_timestamp(),clock_timestamp()+interval '30 seconds') on conflict(table_id) do nothing;
 select * into l from public.pos_table_locks where table_id=t.id for update;
 if not found then raise exception 'Table locked; retry'; end if;
 if l.device_id<>v_device and l.expires_at>clock_timestamp() then raise exception 'Table locked; retry'; end if;
 update public.pos_table_locks set device_id=v_device,device_label='Waiter',user_id=v_uid,locked_at=clock_timestamp(),expires_at=clock_timestamp()+interval '30 seconds' where table_id=t.id;
 -- Read current bill only after locking. Keep existing items, discounts and notes.
 select * into o from public.orders where table_id=t.id and status in ('open','ready_to_pay') for update;
 if found and exists(select 1 from public.payments where order_id=o.id) then raise exception 'Payment already exists; contact cashier'; end if;
 if o.id is null then
  select * into settings from public.restaurant_settings where id=1;
  if not found then raise exception 'Restaurant VAT settings missing'; end if;
  v_mode:=settings.vat_mode; v_rate:=settings.vat_rate; v_discount:=0;
  insert into public.orders(order_number,table_id,table_number,status,opened_by,vat_mode,vat_rate)
  values('TPG-W-'||replace(p_request_id::text,'-',''),t.id,t.table_number,'open',v_uid,v_mode,v_rate) returning * into o;
 else
  v_mode:=coalesce(o.vat_mode,'inclusive'); v_rate:=o.vat_rate; v_discount:=o.discount;
 end if;
 -- Validate on the server and take prices/names only from the real catalog.
 for r in select * from jsonb_to_recordset(p_items) as x(menu_item_id uuid,quantity integer) loop
  if r.menu_item_id is null or r.quantity is null or r.quantity not between 1 and 999 then raise exception 'Invalid quantity'; end if;
  select * into m from public.menu_items where id=r.menu_item_id and available for share;
  if not found then raise exception 'Menu unavailable; refresh menu'; end if;
  insert into public.order_items(order_id,menu_item_id,item_name,unit_price,quantity,note)
  values(o.id,m.id,coalesce(m.name_lo,m.name_th,m.name_en),m.price,r.quantity,'');
  v_items:=v_items||jsonb_build_array(jsonb_build_object('name',coalesce(m.name_lo,m.name_th,m.name_en),'quantity',r.quantity));
 end loop;
 select coalesce(sum(unit_price*quantity),0) into v_sum from public.order_items where order_id=o.id;
 v_net:=greatest(0,v_sum-v_discount);
 if v_mode='inclusive' then v_sub:=round(v_net/(1+v_rate/100),2); v_tax:=v_net-v_sub; v_grand:=v_net;
 else v_sub:=v_net; v_tax:=round(v_sub*v_rate/100,2); v_grand:=v_sub+v_tax; end if;
 update public.orders set status='open',subtotal=v_sub,vat_amount=v_tax,grand_total=v_grand where id=o.id;
 insert into public.waiter_tickets(request_id,waiter_id,order_id,table_id,table_number,items,saved_at)
 values(p_request_id,v_uid,o.id,t.id,t.table_number,v_items,clock_timestamp()) returning * into k;
 -- Transaction commits the bill, items and immutable ticket together.
 delete from public.pos_table_locks where table_id=t.id and device_id=v_device;
 return jsonb_build_object('request_id',k.request_id,'table_number',k.table_number,'items',k.items,'saved_at',k.saved_at);
end $$;
revoke all on function public.waiter_access(),public.waiter_tables(),public.waiter_history(),public.waiter_submit(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.waiter_access(),public.waiter_tables(),public.waiter_history(),public.waiter_submit(uuid,uuid,jsonb) to authenticated;
commit;
notify pgrst,'reload schema';
