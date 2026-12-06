-- Fire-S Test only. Do not run on the live database until testing is finished.
-- Stops a cancelled company being opened again by an automatic PayFast debit
-- that nobody started. A real Subscribe after cancel still opens on that checkout.
-- Inspections are not deleted.

begin;

create or replace function public.fire_s_reactivated_by_unsolicited_debit(p_company_id uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_payload jsonb;
  v_checkout_m text;
  v_pf text;
  v_paid_m text;
begin
  if p_company_id is null then
    return false;
  end if;

  select a.payload
    into v_payload
    from public.fire_s_entitlement_audit a
   where a.company_id = p_company_id
     and a.event = 'LIFECYCLE_REACTIVATE'
     and coalesce(a.payload->>'source', '') = 'reopen_paid_checkout'
   order by a.created_at desc
   limit 1;

  if v_payload is null then
    return false;
  end if;

  v_checkout_m := nullif(trim(v_payload->>'m_payment_id'), '');
  v_pf := nullif(trim(v_payload->>'payfast_payment_id'), '');
  if v_checkout_m is null or v_pf is null then
    return false;
  end if;

  if exists (
    select 1
      from public.fire_s_payment_events paid
     where paid.company_id = p_company_id
       and paid.payment_status = 'COMPLETE'
       and paid.m_payment_id = v_checkout_m
  ) then
    return false;
  end if;

  select nullif(trim(e.m_payment_id), '')
    into v_paid_m
    from public.fire_s_payment_events e
   where e.company_id = p_company_id
     and e.payfast_payment_id = v_pf
     and e.payment_status = 'COMPLETE'
   order by e.created_at desc
   limit 1;

  return v_paid_m is not null and v_paid_m is distinct from v_checkout_m;
end;
$$;

create or replace function public.fire_s_undo_unsolicited_reopen(p_company_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  if p_company_id is null then
    return false;
  end if;
  if not public.fire_s_reactivated_by_unsolicited_debit(p_company_id) then
    return false;
  end if;

  perform set_config('fire_s.entitlement_write', 'on', true);

  update public.fire_s_company_subscriptions s
     set status = 'cancelled',
         cancelled_at = coalesce(s.cancelled_at, now()),
         next_billing_at = null,
         updated_at = now()
   where s.company_id = p_company_id
     and s.status is distinct from 'cancelled';

  update public.companies c
     set subscription_status = 'cancelled',
         billing_status = 'cancelled',
         entitlement_status = 'subscription_cancelled',
         entitlement_updated_at = now(),
         updated_at = now()
   where c.id = p_company_id;

  begin
    perform public.fire_s_audit_entitlement(
      p_company_id,
      'ITN_RENEWAL_AFTER_CANCEL',
      jsonb_build_object(
        'source', 'undo_unsolicited_reopen',
        'keep_data', true
      )
    );
  exception when others then
    null;
  end;

  return true;
end;
$$;

create or replace function public.fire_s_reopen_paid_checkout(p_company_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sub public.fire_s_company_subscriptions%rowtype;
  v_cancel_at timestamptz;
  v_m text;
  v_paid public.fire_s_payment_events%rowtype;
  v_interval text;
  v_start timestamptz;
  v_end timestamptz;
begin
  if p_company_id is null then
    return false;
  end if;

  perform set_config('fire_s.entitlement_write', 'on', true);

  select s.*
    into v_sub
    from public.fire_s_company_subscriptions s
   where s.company_id = p_company_id
   for update;

  if v_sub.id is null or v_sub.status = 'active' then
    return false;
  end if;

  v_cancel_at := coalesce(
    v_sub.cancelled_at,
    (
      select max(a.created_at)
        from public.fire_s_entitlement_audit a
       where a.company_id = p_company_id
         and a.event in ('LIFECYCLE_CANCELLED', 'SUBSCRIPTION_CANCELLED')
    )
  );

  if v_cancel_at is null then
    return false;
  end if;

  select e.m_payment_id
    into v_m
    from public.fire_s_payment_events e
   where e.company_id = p_company_id
     and e.event_type = 'checkout'
     and e.payment_status = 'payment_pending'
     and e.m_payment_id is not null
     and e.created_at > v_cancel_at
   order by e.created_at desc
   limit 1;

  if v_m is null then
    return false;
  end if;

  select e.*
    into v_paid
    from public.fire_s_payment_events e
   where e.company_id = p_company_id
     and e.payment_status = 'COMPLETE'
     and e.m_payment_id = v_m
   order by e.created_at desc
   limit 1;

  if v_paid.id is null then
    return false;
  end if;

  v_interval := lower(coalesce(v_sub.billing_interval, 'monthly'));
  if v_paid.amount is not null and abs(v_paid.amount - 2500) <= 0.01 then
    v_interval := 'annual';
  elsif v_paid.amount is not null and abs(v_paid.amount - 250) <= 0.01 then
    v_interval := 'monthly';
  end if;
  if v_interval not in ('monthly', 'annual') then
    v_interval := 'monthly';
  end if;

  v_start := coalesce(v_paid.occurred_at, v_paid.created_at, now());
  v_end := v_start + case when v_interval = 'annual' then interval '1 year' else interval '1 month' end;

  update public.fire_s_company_subscriptions s
     set status = 'active',
         provider = 'payfast',
         billing_interval = v_interval,
         subscription_started_at = coalesce(s.subscription_started_at, v_start),
         current_period_start = v_start,
         current_period_end = v_end,
         cancelled_at = null,
         grace_ends_at = null,
         last_payment_failed_at = null,
         last_failed_payment_id = null,
         payfast_subscription_token = coalesce(nullif(trim(v_paid.payfast_token), ''), s.payfast_subscription_token),
         payfast_payment_id = coalesce(nullif(trim(v_paid.payfast_payment_id), ''), s.payfast_payment_id),
         last_payment_at = v_start,
         next_billing_at = v_end,
         updated_at = now()
   where s.id = v_sub.id;

  begin
    perform public.fire_s_audit_entitlement(
      p_company_id,
      'LIFECYCLE_REACTIVATE',
      jsonb_build_object(
        'source', 'reopen_paid_checkout',
        'm_payment_id', v_m,
        'payfast_payment_id', v_paid.payfast_payment_id,
        'keep_data', true
      )
    );
  exception when others then
    null;
  end;

  return true;
end;
$$;

create or replace function public.fire_s_apply_payfast_itn(
  p_m_payment_id text,
  p_payfast_payment_id text,
  p_payment_status text,
  p_amount numeric,
  p_company_id uuid default null,
  p_token text default null,
  p_plan_code text default 'standard',
  p_billing_interval text default null,
  p_payload jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_m text := nullif(trim(p_m_payment_id), '');
  v_pf text := nullif(trim(p_payfast_payment_id), '');
  v_status text := upper(nullif(trim(p_payment_status), ''));
  v_token text := nullif(trim(p_token), '');
  v_plan text := lower(nullif(trim(p_plan_code), ''));
  v_interval text := lower(nullif(trim(p_billing_interval), ''));
  v_company uuid := p_company_id;
  v_from_m uuid;
  v_from_token uuid;
  v_sub public.fire_s_company_subscriptions%rowtype;
  v_existing public.fire_s_payment_events%rowtype;
  v_event uuid;
  v_expected numeric;
  v_start timestamptz;
  v_end timestamptz;
  v_next timestamptz;
  v_applied boolean := false;
  v_extended boolean := false;
  v_duplicate boolean := false;
  v_already boolean := false;
  v_audit text;
  v_new_status text;
  v_from_status text;
  v_kind text;
  v_token_changed boolean := false;
  v_grace int := public.fire_s_payment_grace_days();
  v_user_cancelled boolean := false;
  v_prior_complete boolean := false;
  v_open_checkout boolean := false;
  v_fresh_checkout boolean := false;
  v_ignore_renewal boolean := false;
  v_cancel_remote boolean := false;
  v_cancel_at timestamptz;
  v_explicit_reopen boolean := false;
begin
  if v_pf is null or length(v_pf) < 3 then
    raise exception 'Unknown company or payment reference';
  end if;
  if v_status is null or v_status not in ('COMPLETE', 'FAILED', 'CANCELLED') then
    raise exception 'Unknown company or payment reference';
  end if;

  if v_plan is null or v_plan not in ('standard', 'seat') then
    v_plan := 'standard';
  end if;

  select e.company_id
    into v_from_m
    from public.fire_s_payment_events e
   where v_m is not null
     and e.m_payment_id = v_m
   order by e.created_at desc
   limit 1;

  if v_token is not null then
    select s.company_id
      into v_from_token
      from public.fire_s_company_subscriptions s
     where s.payfast_subscription_token = v_token
     limit 1;
  end if;

  if v_from_m is null and v_from_token is null then
    raise exception 'Unknown company or payment reference';
  end if;

  if v_from_m is not null and v_from_token is not null and v_from_m <> v_from_token then
    raise exception 'Company does not match payment reference';
  end if;

  v_company := coalesce(v_from_m, v_from_token);

  if p_company_id is not null and p_company_id <> v_company then
    raise exception 'Company does not match payment reference';
  end if;

  if not exists (select 1 from public.companies c where c.id = v_company) then
    raise exception 'Unknown company or payment reference';
  end if;

  perform set_config('fire_s.entitlement_write', 'on', true);

  select *
    into v_existing
    from public.fire_s_payment_events e
   where e.provider = 'payfast'
     and e.payfast_payment_id = v_pf
     and e.payment_status = v_status
   limit 1;

  select s.*
    into v_sub
    from public.fire_s_company_subscriptions s
   where s.company_id = v_company
   for update;

  if not found then
    perform public.fire_s_sync_subscription_from_company(v_company);
    select s.*
      into v_sub
      from public.fire_s_company_subscriptions s
     where s.company_id = v_company
     for update;
  end if;

  if v_sub.id is null then
    raise exception 'Unknown company or payment reference';
  end if;

  v_from_status := v_sub.status;

  v_cancel_at := coalesce(
    v_sub.cancelled_at,
    (
      select max(a.created_at)
        from public.fire_s_entitlement_audit a
       where a.company_id = v_company
         and a.event in ('LIFECYCLE_CANCELLED', 'SUBSCRIPTION_CANCELLED')
    )
  );

  -- Owner cancel is the last word. A later PayFast debit is not a new request
  -- unless Subscribe was started again after that cancel.
  select exists (
    select 1
      from public.fire_s_entitlement_audit a
     where a.company_id = v_company
       and a.event in ('LIFECYCLE_CANCELLED', 'SUBSCRIPTION_CANCELLED')
       and a.created_at > coalesce((
         select max(c.created_at)
           from public.fire_s_entitlement_audit c
          where c.company_id = v_company
            and c.event = 'CHECKOUT_STARTED'
       ), '-infinity'::timestamptz)
  ) into v_user_cancelled;

  if v_interval is null or v_interval not in ('monthly', 'annual') then
    v_interval := coalesce(v_sub.billing_interval, 'monthly');
  end if;
  if v_interval not in ('monthly', 'annual') then
    v_interval := 'monthly';
  end if;

  v_expected := case when v_interval = 'annual' then 2500 else 250 end;

  if v_status in ('COMPLETE', 'FAILED') then
    if p_amount is null or abs(p_amount - v_expected) > 0.01 then
      raise exception 'Authoritative amount mismatch';
    end if;
  elsif p_amount is not null and p_amount > 0 and abs(p_amount - v_expected) > 0.01 then
    raise exception 'Authoritative amount mismatch';
  end if;

  if v_token is not null
     and v_sub.payfast_subscription_token is not null
     and v_token is distinct from v_sub.payfast_subscription_token then
    v_token_changed := true;
  end if;

  if v_existing.id is not null and v_existing.processed_at is not null then
    v_duplicate := true;
    v_already := true;
    v_event := v_existing.id;
    v_audit := 'ITN_ALREADY_PROCESSED';
  elsif v_sub.payfast_payment_id is not distinct from v_pf
     and (
       (v_status = 'COMPLETE' and v_sub.status = 'active')
       or (v_status = 'FAILED' and v_sub.status = 'past_due')
       or (v_status = 'CANCELLED' and v_sub.status = 'cancelled')
     ) then
    v_duplicate := true;
    v_already := true;
    if v_existing.id is not null then
      v_event := v_existing.id;
      perform public.fire_s_mark_payment_event_processed(v_event);
    end if;
    v_audit := 'ITN_ALREADY_PROCESSED';
  else
    begin
      v_event := public.fire_s_record_payment_event(
        v_company,
        v_pf,
        v_m,
        coalesce(p_amount, v_expected),
        v_status,
        'itn',
        coalesce(p_payload, '{}'::jsonb),
        v_token,
        'payfast',
        now()
      );
    exception when unique_violation then
      select e.*
        into v_existing
        from public.fire_s_payment_events e
       where e.provider = 'payfast'
         and e.payfast_payment_id = v_pf
         and e.payment_status = v_status
       limit 1;
      v_event := v_existing.id;
      if v_existing.processed_at is not null then
        v_duplicate := true;
        v_already := true;
        v_audit := 'ITN_ALREADY_PROCESSED';
      end if;
    end;
  end if;

  if not v_already then
    if v_m is not null then
      select exists (
        select 1
          from public.fire_s_payment_events e
         where e.company_id = v_company
           and e.m_payment_id = v_m
           and e.payment_status = 'COMPLETE'
           and e.id is distinct from v_event
      ) into v_prior_complete;
      select exists (
        select 1
          from public.fire_s_payment_events e
         where e.company_id = v_company
           and e.m_payment_id = v_m
           and e.payment_status = 'payment_pending'
           and e.event_type = 'checkout'
      ) into v_open_checkout;
    end if;
    v_fresh_checkout := v_open_checkout and not v_prior_complete;
    v_explicit_reopen := public.fire_s_payfast_explicit_reopen(
      v_company, v_m, v_event, v_cancel_at
    );

    if v_status = 'COMPLETE' then
      -- A checkout started after cancel reopens this same company.
      -- An old debit (no new checkout) must not.
      -- Active only because an earlier notice ignored cancel: put it back.
      -- payment_pending without a fresh checkout is the old subscription debiting.
      v_ignore_renewal :=
        not v_explicit_reopen
        and (
          v_from_status in ('cancelled', 'expired')
          or (
            v_user_cancelled
            and not v_fresh_checkout
            and v_from_status is distinct from 'payment_pending'
          )
          or (
            v_from_status = 'payment_pending'
            and not v_fresh_checkout
          )
          or (
            v_from_status in ('active', 'past_due')
            and public.fire_s_reactivated_by_unsolicited_debit(v_company)
          )
        );
      if v_ignore_renewal then
        update public.fire_s_company_subscriptions s
           set status = case
                 when v_from_status = 'expired' then 'expired'
                 else 'cancelled'
               end,
               cancelled_at = coalesce(s.cancelled_at, now()),
               next_billing_at = null,
               updated_at = now()
         where s.id = v_sub.id;
        v_new_status := case
          when v_from_status = 'expired' then 'expired'
          else 'cancelled'
        end;
        v_applied := true;
        v_extended := false;
        v_audit := 'ITN_RENEWAL_AFTER_CANCEL';
        v_cancel_remote := true;
      else
      v_kind := case
        when v_explicit_reopen then 'LIFECYCLE_REACTIVATE'
        when v_from_status = 'payment_pending' and v_sub.cancelled_at is not null then 'LIFECYCLE_REACTIVATE'
        when v_from_status in ('active', 'past_due')
         and v_sub.current_period_end is not null
         and v_sub.current_period_end > now() then 'LIFECYCLE_RECURRING'
        else 'LIFECYCLE_INITIAL'
      end;
      v_start := case
        when v_kind = 'LIFECYCLE_RECURRING' then v_sub.current_period_end
        else now()
      end;
      v_end := v_start + case when v_interval = 'annual' then interval '1 year' else interval '1 month' end;
      v_next := v_end;
      update public.fire_s_company_subscriptions s
         set status = 'active',
             provider = 'payfast',
             plan_code = v_plan,
             billing_interval = v_interval,
             subscription_started_at = coalesce(s.subscription_started_at, now()),
             current_period_start = v_start,
             current_period_end = v_end,
             cancelled_at = null,
             grace_ends_at = null,
             last_payment_failed_at = null,
             last_failed_payment_id = null,
             payfast_subscription_token = coalesce(v_token, s.payfast_subscription_token),
             payfast_payment_id = v_pf,
             last_payment_at = now(),
             next_billing_at = v_next,
             updated_at = now()
       where s.id = v_sub.id;
      v_applied := true;
      v_extended := true;
      v_new_status := 'active';
      v_audit := v_kind;
      end if;
    elsif v_status = 'FAILED' then
      if v_from_status in ('cancelled', 'expired')
         or (v_user_cancelled and v_from_status is distinct from 'payment_pending') then
        update public.fire_s_company_subscriptions s
           set status = 'cancelled',
               cancelled_at = coalesce(s.cancelled_at, now()),
               next_billing_at = null,
               provider = 'payfast',
               last_payment_failed_at = now(),
               last_failed_payment_id = v_pf,
               payfast_subscription_token = coalesce(v_token, s.payfast_subscription_token),
               payfast_payment_id = coalesce(s.payfast_payment_id, v_pf),
               updated_at = now()
         where s.id = v_sub.id;
        v_applied := true;
        v_extended := false;
        v_new_status := 'cancelled';
        v_audit := 'ITN_RENEWAL_AFTER_CANCEL';
        v_cancel_remote := true;
      else
      update public.fire_s_company_subscriptions s
         set status = case
               when s.status in ('cancelled', 'expired', 'trialing') then s.status
               else 'past_due'
             end,
             provider = 'payfast',
             grace_ends_at = coalesce(
               s.grace_ends_at,
               greatest(coalesce(s.current_period_end, now()), now())
                 + make_interval(days => v_grace)
             ),
             last_payment_failed_at = now(),
             last_failed_payment_id = v_pf,
             payfast_subscription_token = coalesce(v_token, s.payfast_subscription_token),
             payfast_payment_id = coalesce(s.payfast_payment_id, v_pf),
             updated_at = now()
       where s.id = v_sub.id
      returning s.status into v_new_status;
      v_applied := true;
      v_extended := false;
      v_audit := 'LIFECYCLE_FAILED_GRACE';
      end if;
    else
      update public.fire_s_company_subscriptions s
         set status = 'cancelled',
             provider = 'payfast',
             cancelled_at = coalesce(s.cancelled_at, now()),
             next_billing_at = null,
             payfast_subscription_token = coalesce(v_token, s.payfast_subscription_token),
             payfast_payment_id = coalesce(s.payfast_payment_id, v_pf),
             updated_at = now()
       where s.id = v_sub.id;
      v_applied := true;
      v_extended := false;
      v_new_status := 'cancelled';
      v_audit := 'LIFECYCLE_CANCELLED';
    end if;

    if v_event is not null then
      perform public.fire_s_mark_payment_event_processed(v_event);
    end if;
  else
    select s.status into v_new_status
      from public.fire_s_company_subscriptions s
     where s.id = v_sub.id;
    v_explicit_reopen := public.fire_s_payfast_explicit_reopen(
      v_company, v_m, v_event, v_cancel_at
    );
    if v_explicit_reopen and v_status = 'COMPLETE' and v_new_status is distinct from 'active' then
      if public.fire_s_reopen_paid_checkout(v_company) then
        v_new_status := 'active';
        v_applied := true;
        v_extended := true;
        v_audit := 'LIFECYCLE_REACTIVATE';
      end if;
      v_cancel_remote := false;
    elsif v_user_cancelled and v_new_status in ('active', 'past_due') and not v_explicit_reopen then
      update public.fire_s_company_subscriptions s
         set status = 'cancelled',
             cancelled_at = coalesce(s.cancelled_at, now()),
             next_billing_at = null,
             updated_at = now()
       where s.id = v_sub.id;
      v_new_status := 'cancelled';
      v_applied := true;
    end if;
    if not v_explicit_reopen and (
      v_new_status in ('cancelled', 'expired')
      or (v_user_cancelled and v_new_status in ('active', 'past_due', 'cancelled'))
    ) then
      v_cancel_remote := true;
    end if;
  end if;

  begin
    perform public.fire_s_audit_entitlement(
      v_company,
      v_audit,
      jsonb_build_object(
        'm_payment_id', v_m,
        'payfast_payment_id', v_pf,
        'payment_status', v_status,
        'amount', p_amount,
        'expected_amount', v_expected,
        'billing_interval', v_interval,
        'payment_event_id', v_event,
        'subscription_id', v_sub.id,
        'from_status', v_from_status,
        'to_status', coalesce(v_new_status, v_sub.status),
        'applied', v_applied,
        'extended', v_extended,
        'duplicate', v_duplicate,
        'already_processed', v_already,
        'token_changed', v_token_changed,
        'payment_grace_days', v_grace,
        'user_cancelled', v_user_cancelled,
        'fresh_checkout', v_fresh_checkout,
        'explicit_reopen', v_explicit_reopen,
        'payfast_cancel_required', v_cancel_remote,
        'keep_data', true
      )
    );
    if v_token_changed and not v_already then
      perform public.fire_s_audit_entitlement(
        v_company,
        'LIFECYCLE_TOKEN_CHANGED',
        jsonb_build_object('keep_data', true, 'subscription_id', v_sub.id)
      );
    end if;
  exception when others then
    null;
  end;

  return jsonb_build_object(
    'ok', true,
    'applied', v_applied,
    'extended', v_extended,
    'duplicate', v_duplicate,
    'already_processed', v_already,
    'token_changed', v_token_changed,
    'payfast_cancel_required', v_cancel_remote,
    'company_id', v_company,
    'subscription_id', v_sub.id,
    'payment_event_id', v_event,
    'm_payment_id', v_m,
    'payfast_payment_id', v_pf,
    'payment_status', v_status,
    'from_status', v_from_status,
    'status', coalesce(v_new_status, v_sub.status),
    'billing_interval', v_interval,
    'current_period_end', v_end,
    'deleted_inspections', false,
    'keep_data', true
  );
end;
$$;

create or replace function public.fire_s_get_company_billing(p_company_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_company uuid := p_company_id;
  v_sub public.fire_s_company_subscriptions%rowtype;
  v_info jsonb := '{}'::jsonb;
begin
  if v_uid is null then
    raise exception 'Not authenticated';
  end if;

  if v_company is null then
    begin
      select mc.out_company_id into v_company
      from public.fire_s_my_company() mc
      limit 1;
    exception when others then
      v_company := null;
    end;
  end if;

  if v_company is null then
    select m.company_id into v_company
    from public.company_members m
    where m.user_id = v_uid
      and coalesce(m.status, 'active') = 'active'
    order by case lower(coalesce(m.role, ''))
      when 'company_owner' then 0
      when 'owner' then 1
      when 'super_admin' then 2
      else 3
    end
    limit 1;
  end if;

  if v_company is null then
    return jsonb_build_object(
      'company_id', null,
      'plan', 'standard',
      'billing_interval', null,
      'subscription_status', 'none',
      'status', 'subscription_required',
      'can_subscribe', true,
      'can_cancel', false,
      'keep_data', true,
      'authority', 'server'
    );
  end if;

  if not public.fire_s_is_super_admin()
     and not public.fire_s_is_company_member(v_company) then
    raise exception 'Not allowed to read another company billing';
  end if;

  begin
    perform public.fire_s_undo_unsolicited_reopen(v_company);
    perform public.fire_s_reopen_paid_checkout(v_company);
  exception when others then
    null;
  end;

  select s.* into v_sub
    from public.fire_s_company_subscriptions s
   where s.company_id = v_company;

  begin
    v_info := public.fire_s_compute_entitlement(v_company);
  exception when others then
    v_info := '{}'::jsonb;
  end;

  return jsonb_build_object(
    'company_id', v_company,
    'plan', coalesce(v_info->>'plan', v_sub.plan_code, 'standard'),
    'billing_interval', coalesce(v_info->>'billing_interval', v_sub.billing_interval),
    'subscription_status', coalesce(v_sub.status, v_info->>'subscription_status'),
    'status', v_info->>'status',
    'reason', v_info->>'reason',
    'allowed', coalesce((v_info->>'allowed')::boolean, false),
    'in_grace', coalesce((v_info->>'in_grace')::boolean, false),
    'trial_ends_at', v_info->>'trial_ends_at',
    'paid_through', v_info->>'subscription_paid_through',
    'next_billing_at', v_sub.next_billing_at,
    'last_successful_payment_at', v_sub.last_payment_at,
    'last_payment_failed_at', v_sub.last_payment_failed_at,
    'grace_ends_at', v_sub.grace_ends_at,
    'access_until', v_info->>'access_until',
    'payment_grace_days', public.fire_s_payment_grace_days(),
    'cancel_keeps_access_until_paid_through', public.fire_s_cancel_keeps_access(),
    'keep_data', true,
    'can_subscribe', true,
    'can_cancel', public.fire_s_is_super_admin() or public.fire_s_can_manage_company(v_company),
    'authority', 'server'
  );
end;
$$;

create or replace function public.fire_s_refresh_entitlement_status(p_company_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_info jsonb;
  v_status text;
  v_reason text;
  v_used int;
  v_prev text;
begin
  perform set_config('fire_s.entitlement_write', 'on', true);
  begin
    perform public.fire_s_undo_unsolicited_reopen(p_company_id);
    perform public.fire_s_reopen_paid_checkout(p_company_id);
  exception when others then
    null;
  end;
  v_info := public.fire_s_compute_entitlement(p_company_id);
  v_status := v_info->>'status';
  v_reason := v_info->>'reason';
  v_used := coalesce((v_info->>'trial_inspections_used')::int, 0);

  select c.entitlement_status into v_prev
  from public.companies c
  where c.id = p_company_id;

  update public.companies c
     set entitlement_status = v_status,
         trial_inspections_used = v_used,
         entitlement_updated_at = now(),
         updated_at = now()
   where c.id = p_company_id;

  if v_reason = 'trial_limit_reached' and coalesce(v_prev, '') is distinct from 'trial_limit_reached' then
    perform public.fire_s_audit_entitlement(p_company_id, 'TRIAL_LIMIT_REACHED', v_info);
  elsif v_reason = 'trial_expired' and coalesce(v_prev, '') is distinct from 'trial_expired' then
    perform public.fire_s_audit_entitlement(p_company_id, 'TRIAL_EXPIRED', v_info);
  end if;

  return v_info;
end;
$$;

revoke all on function public.fire_s_reactivated_by_unsolicited_debit(uuid) from public;
revoke all on function public.fire_s_reactivated_by_unsolicited_debit(uuid) from anon;
revoke all on function public.fire_s_reactivated_by_unsolicited_debit(uuid) from authenticated;
grant execute on function public.fire_s_reactivated_by_unsolicited_debit(uuid) to service_role;

revoke all on function public.fire_s_undo_unsolicited_reopen(uuid) from public;
revoke all on function public.fire_s_undo_unsolicited_reopen(uuid) from anon;
revoke all on function public.fire_s_undo_unsolicited_reopen(uuid) from authenticated;
grant execute on function public.fire_s_undo_unsolicited_reopen(uuid) to service_role;

commit;
