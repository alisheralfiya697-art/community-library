# Community Library — Incorrect vs. Correct SQL Changes

## 1. Table Creation Order & Foreign-Key Dependency (SQL Error)

- **Incorrect (`migration_broken.sql`):**
  `loans` is created in Section 3 before `books` in Section 4, even though `loans.book_id` references `books(id)`:
  ```sql
  -- Section 3: LOANS (created too early)
  create table loans (
    ...
    book_id uuid not null references books(id) on delete cascade,
    ...
  );

  -- Section 4: BOOKS (created after loans)
  create table books (...);
  ```
  **Result:** PostgreSQL fails with `ERROR: relation "books" does not exist`.

- **Correct (`migration.sql`):**
  Create `books` in Section 3 **before** `loans` in Section 4:
  ```sql
  -- Section 3: BOOKS
  create table books (...);

  -- Section 4: LOANS
  create table loans (
    ...
    book_id uuid not null references books(id) on delete cascade,
    ...
  );
  ```

---

## 2. Column Typo vs. Check Constraint Mismatch (SQL Error)

- **Incorrect (`migration_broken.sql`):**
  ```sql
  ratng        int,
  check (rating between 1 and 5)
  ```
  **Result:** PostgreSQL fails with `ERROR: column "rating" does not exist`.

- **Correct (`migration.sql`):**
  ```sql
  rating       int,
  check (rating between 1 and 5)
  ```

---

## 3. Silent RLS Lockout on `books` (No SQL Error)

- **Incorrect (`migration_broken.sql`):**
  RLS is enabled on `books`, but no `SELECT` policy is created for `books`:
  ```sql
  alter table books enable row level security;
  -- (No policy for books!)
  ```
  **Result:** Migration runs without any SQL error (and the SQL Editor bypasses RLS as `postgres`), **but** all public/visitor (`anon` and `authenticated`) reads on `books` silently return `0` rows.

- **Correct (`migration.sql`):**
  Add a public read-only `SELECT` policy on `books` (with no insert/update/delete policies):
  ```sql
  create policy books_public_read on books
    for select
    to anon, authenticated
    using (true);
  ```

---

## 4. `auth.uid()` Mapping vs. `members.id` (RLS Security & Correctness)

- **Incorrect (`migration_broken.sql`):**
  `members.id` uses `default gen_random_uuid()`, generating random UUIDs independent of `auth.users.id`. Yet the RLS policies assumed `auth.uid() = id`:
  ```sql
  create policy members_own_row on members
    for select
    using (auth.uid() = id);

  create policy loans_own_rows on loans
    for select
    using (auth.uid() = member_id);
  ```
  **Result:** Independently generated UUIDs in `members.id` do not represent authenticated Supabase users (`auth.uid()`).

- **Correct (`migration.sql`):**
  Add an optional `user_id` column referencing `auth.users(id)` and scope both policies `to authenticated` using `user_id`:
  ```sql
  create table members (
    id          uuid primary key default gen_random_uuid(),
    user_id     uuid unique references auth.users(id) on delete set null,
    full_name   text not null,
    email       text not null unique,
    joined_on   date not null default current_date,
    is_active   boolean not null default true
  );

  create policy members_own_row on members
    for select
    to authenticated
    using (auth.uid() = user_id);

  create policy loans_own_rows on loans
    for select
    to authenticated
    using (
      exists (
        select 1
          from members m
         where m.id = loans.member_id
           and m.user_id = auth.uid()
      )
    );
  ```
  Seeded members keep `user_id = null`, so all seeded member records and loan history remain completely private until linked to a real `auth.users` account.
