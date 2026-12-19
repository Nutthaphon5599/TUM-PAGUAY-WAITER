-- First create a NEW email/password user in Authentication > Users (do not share password yet).
-- Replace the email below with that account. Never use an existing cashier/owner account.
-- Existing auth trigger creates a default admin profile; this script disables it and enrolls the waiter atomically.
begin;
do $$ declare v_id uuid; v_email text:='REPLACE_WITH_WAITER_EMAIL@example.com'; begin
 select id into v_id from auth.users where lower(email)=lower(v_email);
 if v_id is null then raise exception 'Create Auth user and replace email first'; end if;
 if exists(select 1 from public.admin_profiles where user_id=v_id and role='owner') then raise exception 'Do not enroll the owner'; end if;
 if not exists(select 1 from public.waiter_accounts where user_id=v_id) and (exists(select 1 from public.orders where opened_by=v_id or closed_by=v_id) or exists(select 1 from public.payments where paid_by=v_id)) then raise exception 'Use a new account, not an existing POS user'; end if;
 update public.admin_profiles set active=false where user_id=v_id;
 insert into public.waiter_accounts(user_id,active) values(v_id,true) on conflict(user_id) do update set active=true;
end $$;
commit;
-- To disable a waiter, set active=false in waiter_accounts. Do not delete membership.
