-- ============================================================================
-- COMMUNITY LIBRARY — DATABASE MIGRATION 002
-- Part 2: Book Reservation System & Return Notification Workflow
--
-- Prerequisites: migration.sql must have already been applied.
-- Run this in your own Supabase project's SQL Editor.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1. RESERVATIONS TABLE
--    Tracks member reservations for books and notification lifecycle.
-- ----------------------------------------------------------------------------

create table reservations (
  id           uuid primary key default gen_random_uuid(),
  member_id    uuid not null references members(id) on delete cascade,
  book_id      uuid not null references books(id) on delete cascade,
  reserved_on  timestamptz not null default now(),
  status       text not null default 'pending'
               check (status in ('pending', 'notified', 'fulfilled', 'cancelled')),
  notified_on  timestamptz,
  created_at   timestamptz not null default now()
);


-- ----------------------------------------------------------------------------
-- 2. INDEXES
-- ----------------------------------------------------------------------------

-- Enforce at most one open reservation ('pending' or 'notified') per member
-- and book at the database level. Closed reservations ('fulfilled', 'cancelled')
-- do not block future reservations.
create unique index idx_reservations_one_open_per_member_book
  on reservations (member_id, book_id)
  where status in ('pending', 'notified');

-- Support member reservation lookups (and RLS membership checks).
create index idx_reservations_member
  on reservations (member_id);

-- Support fast FIFO queue lookup when a borrowed copy of a book is returned.
create index idx_reservations_book_queue
  on reservations (book_id, reserved_on, created_at, id)
  where status = 'pending';


-- ----------------------------------------------------------------------------
-- 3. ROW LEVEL SECURITY
--
--    Reservation records are private to the member who placed them and must
--    never be readable or writable publicly. Consistent with members and loans,
--    ownership is resolved via members.user_id = auth.uid().
-- ----------------------------------------------------------------------------

alter table reservations enable row level security;

revoke all on table reservations from anon, authenticated;
grant select on table reservations to authenticated;
grant insert (member_id, book_id) on table reservations to authenticated;
grant update (status) on table reservations to authenticated;

-- Members can read only their own reservations.
create policy reservations_own_rows on reservations
  for select
  to authenticated
  using (
    exists (
      select 1
        from members m
       where m.id = reservations.member_id
         and m.user_id = auth.uid()
    )
  );

-- Authenticated members can create reservations only for their own member row,
-- and only in initial 'pending' state with notified_on unset.
create policy reservations_insert_own on reservations
  for insert
  to authenticated
  with check (
    status = 'pending'
    and notified_on is null
    and exists (
      select 1
        from members m
       where m.id = reservations.member_id
         and m.user_id = auth.uid()
    )
  );

-- Authenticated members can cancel only their own currently 'pending'
-- reservation, and cannot mark reservations as 'notified' or 'fulfilled'.
create policy reservations_cancel_own_pending on reservations
  for update
  to authenticated
  using (
    status = 'pending'
    and exists (
      select 1
        from members m
       where m.id = reservations.member_id
         and m.user_id = auth.uid()
    )
  )
  with check (
    status = 'cancelled'
    and notified_on is null
    and exists (
      select 1
        from members m
       where m.id = reservations.member_id
         and m.user_id = auth.uid()
    )
  );


-- ----------------------------------------------------------------------------
-- 4. RETURN NOTIFICATION WORKFLOW
--
--    When a borrowed book is returned (loans.returned_on transitions from NULL
--    to a non-NULL date), atomically promote the earliest eligible 'pending'
--    reservation for that book to 'notified' and populate notified_on.
--
--    Uses FOR UPDATE SKIP LOCKED for concurrency safety if multiple copies of
--    the same book are returned simultaneously. An external worker / webhook
--    can subscribe to reservations where status = 'notified' to deliver the
--    actual email or push notification.
-- ----------------------------------------------------------------------------

create or replace function notify_next_reservation_on_return()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  with next_reservation as (
    select id
      from reservations
     where book_id = new.book_id
       and status = 'pending'
     order by reserved_on asc, created_at asc, id asc
     limit 1
     for update skip locked
  )
  update reservations r
     set status      = 'notified',
         notified_on = now()
    from next_reservation nr
   where r.id = nr.id;

  return new;
end;
$$;

create trigger trg_loans_notify_next_reservation
  after update of returned_on on loans
  for each row
  when (old.returned_on is null and new.returned_on is not null)
  execute function notify_next_reservation_on_return();


-- ----------------------------------------------------------------------------
-- 5. VERIFICATION
--    All eight lines must read PASS. Verification uses isolated subtransactions
--    so no test data is left behind in reservations, members, auth.users, or loans.
-- ----------------------------------------------------------------------------

do $$
declare
  v_table_ok        boolean := false;
  v_rls_ok          boolean := false;
  v_dup_blocked     boolean := false;
  v_reopen_ok       boolean := false;
  v_fk_member_ok    boolean := false;
  v_fk_book_ok      boolean := false;
  v_valid_status_ok boolean := false;
  v_bad_status_ok   boolean := false;
  v_notify_ok       boolean := false;
  v_owner_insert_ok      boolean := false;
  v_owner_cancel_ok      boolean := false;
  v_cancel_only_ok       boolean := false;
  v_col_status_blocked   boolean := false;
  v_col_reserved_blocked boolean := false;
  v_col_created_blocked  boolean := false;
  v_col_notified_blocked boolean := false;
  v_col_id_blocked       boolean := false;
  v_other_blocked        boolean := false;
  v_other_read_count     int     := -1;
  v_other_update_count   int     := -1;
  v_anon_blocked         boolean := false;

  v_member_1        uuid;
  v_member_2        uuid;
  v_book_id         uuid;
  v_fake_uuid       uuid := '00000000-0000-0000-0000-000000000000';
  v_auth_uid_1      uuid;
  v_other_uid       uuid := gen_random_uuid();
  v_res_1           uuid;
  v_res_2           uuid;
  v_loan_id         uuid;
  v_s1              text;
  v_n1              timestamptz;
  v_s2              text;
  v_n2              timestamptz;
begin
  select id into v_member_1 from members order by email asc limit 1;
  select id into v_member_2 from members order by email desc limit 1;
  select id into v_book_id  from books   order by title asc limit 1;

  -- [1/8] Table & RLS check
  select exists (
    select 1
      from information_schema.tables
     where table_schema = 'public'
       and table_name = 'reservations'
  ) into v_table_ok;

  select relrowsecurity
    into v_rls_ok
    from pg_class
   where relnamespace = 'public'::regnamespace
     and relname = 'reservations';

  raise notice '[1/8] reservations table & RLS enabled ..... %',
    case when v_table_ok and v_rls_ok then 'PASS' else 'FAIL' end;

  -- [2/8] Duplicate open reservation prevention (partial unique index)
  begin
    insert into reservations (member_id, book_id, status)
    values (v_member_1, v_book_id, 'pending');

    begin
      insert into reservations (member_id, book_id, status)
      values (v_member_1, v_book_id, 'pending');
    exception when unique_violation then
      v_dup_blocked := true;
    end;

    -- Updating to 'cancelled' closes it, allowing a fresh open reservation
    update reservations
       set status = 'cancelled'
     where member_id = v_member_1
       and book_id = v_book_id
       and status = 'pending';

    insert into reservations (member_id, book_id, status)
    values (v_member_1, v_book_id, 'notified');

    -- While 'notified' (still open), a second open reservation must also fail
    begin
      insert into reservations (member_id, book_id, status)
      values (v_member_1, v_book_id, 'pending');
      v_dup_blocked := false;
    exception when unique_violation then
      v_reopen_ok := true;
    end;

    raise exception '__verify_rollback__' using errcode = 'P0001';
  exception when sqlstate 'P0001' then
    null;
  end;

  raise notice '[2/8] duplicate open reservations prevented .. %',
    case when v_dup_blocked and v_reopen_ok then 'PASS' else 'FAIL' end;

  -- [3/8] Foreign key enforcement (member_id and book_id)
  begin
    insert into reservations (member_id, book_id)
    values (v_fake_uuid, v_book_id);
  exception when foreign_key_violation then
    v_fk_member_ok := true;
  end;

  begin
    insert into reservations (member_id, book_id)
    values (v_member_1, v_fake_uuid);
  exception when foreign_key_violation then
    v_fk_book_ok := true;
  end;

  raise notice '[3/8] foreign keys enforced ................ %',
    case when v_fk_member_ok and v_fk_book_ok then 'PASS' else 'FAIL' end;

  -- [4/8] Reservation status constraints
  begin
    insert into reservations (member_id, book_id, status)
    values
      (v_member_1, v_book_id, 'fulfilled'),
      (v_member_1, v_book_id, 'cancelled'),
      (v_member_1, v_book_id, 'pending'),
      (v_member_2, v_book_id, 'notified');
    v_valid_status_ok := true;

    begin
      insert into reservations (member_id, book_id, status)
      values (v_member_2, v_book_id, 'invalid_status');
    exception when check_violation then
      v_bad_status_ok := true;
    end;

    raise exception '__verify_rollback__' using errcode = 'P0001';
  exception when sqlstate 'P0001' then
    null;
  end;

  raise notice '[4/8] reservation statuses enforced ........ %',
    case when v_valid_status_ok and v_bad_status_ok then 'PASS' else 'FAIL' end;

  -- [5/8] Return-notification workflow trigger
  begin
    insert into loans (member_id, book_id, borrowed_on, returned_on)
    values (v_member_1, v_book_id, current_date - 3, null)
    returning id into v_loan_id;

    insert into reservations (member_id, book_id, reserved_on, status)
    values (v_member_1, v_book_id, now() - interval '2 hours', 'pending')
    returning id into v_res_1;

    insert into reservations (member_id, book_id, reserved_on, status)
    values (v_member_2, v_book_id, now() - interval '1 hour', 'pending')
    returning id into v_res_2;

    update loans
       set returned_on = current_date
     where id = v_loan_id;

    select status, notified_on into v_s1, v_n1 from reservations where id = v_res_1;
    select status, notified_on into v_s2, v_n2 from reservations where id = v_res_2;

    if v_s1 = 'notified' and v_n1 is not null
       and v_s2 = 'pending' and v_n2 is null then
      v_notify_ok := true;
    end if;

    raise exception '__verify_rollback__' using errcode = 'P0001';
  exception when sqlstate 'P0001' then
    null;
  end;

  raise notice '[5/8] loan return notifies next pending .... %',
    case when v_notify_ok then 'PASS' else 'FAIL' end;

  -- [6/8]–[8/8] RLS INSERT / CANCEL / CROSS-USER / ANON checks
  begin
    select user_id into v_auth_uid_1
      from members
     where id = v_member_1;

    if v_auth_uid_1 is null then
      select u.id into v_auth_uid_1
        from auth.users u
       where not exists (
         select 1
           from members m
          where m.user_id = u.id
       )
       limit 1;
    end if;

    if v_auth_uid_1 is null then
      v_auth_uid_1 := gen_random_uuid();
      insert into auth.users (id, email)
      values (v_auth_uid_1, 'rls-verify-' || v_auth_uid_1::text || '@example.com');
    end if;

    update members
       set user_id = v_auth_uid_1
     where id = v_member_1
       and user_id is distinct from v_auth_uid_1;

    -- [6/8] Authenticated owner can insert (member_id, book_id) and cancel
    --       own pending reservation, but cannot manually set id, status,
    --       reserved_on, created_at, or notified_on
    set local role authenticated;
    perform set_config('request.jwt.claim.sub', v_auth_uid_1::text, true);

    insert into reservations (member_id, book_id)
    values (v_member_1, v_book_id)
    returning id into v_res_1;
    v_owner_insert_ok := (v_res_1 is not null);

    begin
      update reservations
         set status = 'fulfilled'
       where id = v_res_1;
    exception when insufficient_privilege then
      v_cancel_only_ok := true;
    end;

    update reservations
       set status = 'cancelled'
     where id = v_res_1;
    select status into v_s1 from reservations where id = v_res_1;
    v_owner_cancel_ok := (v_s1 = 'cancelled');

    begin
      insert into reservations (member_id, book_id, status)
      values (v_member_1, v_book_id, 'notified');
    exception when insufficient_privilege then
      v_col_status_blocked := true;
    end;

    begin
      insert into reservations (member_id, book_id, reserved_on)
      values (v_member_1, v_book_id, now() - interval '30 days');
    exception when insufficient_privilege then
      v_col_reserved_blocked := true;
    end;

    begin
      insert into reservations (member_id, book_id, created_at)
      values (v_member_1, v_book_id, now() - interval '30 days');
    exception when insufficient_privilege then
      v_col_created_blocked := true;
    end;

    begin
      insert into reservations (member_id, book_id, notified_on)
      values (v_member_1, v_book_id, now());
    exception when insufficient_privilege then
      v_col_notified_blocked := true;
    end;

    begin
      insert into reservations (id, member_id, book_id)
      values (gen_random_uuid(), v_member_1, v_book_id);
    exception when insufficient_privilege then
      v_col_id_blocked := true;
    end;

    reset role;

    -- [7/8] Another authenticated user cannot read, cancel, or insert
    --       for someone else's member_id
    begin
      set local role authenticated;
      perform set_config('request.jwt.claim.sub', v_other_uid::text, true);

      select count(*) into v_other_read_count
        from reservations
       where id = v_res_1;

      update reservations
         set status = 'cancelled'
       where id = v_res_1;
      get diagnostics v_other_update_count = row_count;

      insert into reservations (member_id, book_id)
      values (v_member_1, v_book_id);
    exception when insufficient_privilege then
      v_other_blocked := true;
    end;

    reset role;

    -- [8/8] Anonymous users cannot insert reservations
    begin
      set local role anon;
      perform set_config('request.jwt.claim.sub', '', true);

      insert into reservations (member_id, book_id)
      values (v_member_1, v_book_id);
    exception when insufficient_privilege then
      v_anon_blocked := true;
    end;

    reset role;

    raise exception '__verify_rollback__' using errcode = 'P0001';
  exception when sqlstate 'P0001' then
    null;
  end;

  raise notice '[6/8] owner column-level insert & cancel ... %',
    case when v_owner_insert_ok
              and v_owner_cancel_ok
              and v_cancel_only_ok
              and v_col_status_blocked
              and v_col_reserved_blocked
              and v_col_created_blocked
              and v_col_notified_blocked
              and v_col_id_blocked
         then 'PASS' else 'FAIL' end;
  raise notice '[7/8] other auth user access blocked ....... %',
    case when v_other_blocked
              and v_other_read_count = 0
              and v_other_update_count = 0
         then 'PASS' else 'FAIL' end;
  raise notice '[8/8] anonymous insert blocked ............. %',
    case when v_anon_blocked then 'PASS' else 'FAIL' end;
end$$;

-- END MIGRATION 002
