# Community Library — Engineering Notes & Submission Readiness

## 1. Original Part 1 Bugs & Fixes (`migration.sql`)

Four bugs were identified and fixed in `migration_broken.sql` while preserving the original structure, comments, 8 seeded books, 3 seeded members, 8 seeded loans, and the 3-check verification block:

1. **Table Creation Order & Foreign-Key Dependency (SQL Error)**
   - **Problem:** `loans` was created before `books`, even though `loans.book_id` defines `references books(id) on delete cascade`. PostgreSQL fails with `ERROR: relation "books" does not exist`.
   - **Fix:** Moved `create table books (...)` ahead of `create table loans (...)` so the dependency order is `members` → `books` → `loans`.

2. **Column Typo vs. Check Constraint Mismatch (SQL Error)**
   - **Problem:** `loans` defined the column as `ratng int`, while the next line defined `check (rating between 1 and 5)`. PostgreSQL fails with `ERROR: column "rating" does not exist`.
   - **Fix:** Renamed `ratng` to `rating`.

3. **Silent RLS Lockout on `books` (No SQL Error)**
   - **Problem:** `alter table books enable row level security;` was enabled with zero `create policy` rules on `books`. Because PostgreSQL RLS is deny-by-default, every `SELECT` from `anon` and `authenticated` API clients returns `0` rows without raising any error.
   - **Fix:** Added `create policy books_public_read on books for select to anon, authenticated using (true);` so visitors can browse books while writes remain blocked.

4. **`auth.uid()` Mapping vs. Randomly Generated `members.id` (Security & Correctness Bug)**
   - **Problem:** `members.id` defaults to `gen_random_uuid()`, producing random UUIDs independent of Supabase `auth.users(id)`. Policies using `auth.uid() = id` (`members`) and `auth.uid() = member_id` (`loans`) never match authenticated Supabase users.
   - **Fix:** Added `user_id uuid unique references auth.users(id) on delete set null` on `members`, scoped `members_own_row` and `loans_own_rows` `to authenticated`, and matched ownership via `members.user_id = auth.uid()`. Seeded members keep `user_id = null`, so seeded member and loan records stay private until explicitly linked to real `auth.users` accounts.

---

## 2. The Hardest Silent RLS Bug

- **Why it is silent:** When you run `migration_broken.sql` (or queries) inside the **Supabase SQL Editor**, commands execute as the `postgres` role, which bypasses RLS. Verification checks such as `select count(*) = 8 from books;` still output `PASS` even though `/rest/v1/books` returns `[]` to every `anon` and `authenticated` browser request.
- **Why it is hardest to catch:** PostgreSQL emits **zero errors and zero warnings** when RLS is enabled on a table with no policies. Similarly, `auth.uid() = id` against a `gen_random_uuid()` column compiles cleanly with no SQL error, yet fails at runtime for real authenticated users. Detecting both requires testing as `anon` and `authenticated` (either via PostgREST HTTP requests or `SET LOCAL ROLE` with `request.jwt.claim.sub` / `request.jwt.claims`).

---

## 3. Reservations Table, Partial Unique Index, RLS Policies & Return Trigger (`migration_002.sql`)

- **`reservations` Schema:**
  - `id uuid primary key default gen_random_uuid()`
  - `member_id uuid not null references members(id) on delete cascade`
  - `book_id uuid not null references books(id) on delete cascade`
  - `reserved_on timestamptz not null default now()`
  - `status text not null default 'pending' check (status in ('pending', 'notified', 'fulfilled', 'cancelled'))`
  - `notified_on timestamptz` (nullable)
  - `created_at timestamptz not null default now()`
- **Duplicate Open Reservation Prevention (Partial Unique Index):**
  ```sql
  create unique index idx_reservations_one_open_per_member_book
    on reservations (member_id, book_id)
    where status in ('pending', 'notified');
  ```
  - Prevents a member from holding multiple simultaneous open (`pending` or `notified`) reservations for the same book.
  - Closed reservations (`fulfilled` or `cancelled`) are excluded from the index, allowing a new reservation later for the same book.
- **RLS & Column-Level Privileges:**
  - `revoke all on table reservations from anon, authenticated;`
  - `grant select on table reservations to authenticated;`
  - `grant insert (member_id, book_id) on table reservations to authenticated;`
  - `grant update (status) on table reservations to authenticated;`
  - `reservations_own_rows` (`FOR SELECT to authenticated`): reads only rows where `members.id = reservations.member_id and members.user_id = auth.uid()`.
  - `reservations_insert_own` (`FOR INSERT to authenticated`): allows insert only when `status = 'pending'`, `notified_on is null`, and `member_id` belongs to `auth.uid()`; column-level `insert (member_id, book_id)` prevents users from supplying `id`, `status`, `reserved_on`, `created_at`, or `notified_on`.
  - `reservations_cancel_own_pending` (`FOR UPDATE to authenticated`): allows cancelling (`status = 'cancelled'`, `notified_on is null`) only the owner's own currently `'pending'` reservation; column-level `update (status)` prevents modifying `member_id`, `book_id`, `reserved_on`, `notified_on`, `created_at`, or `id`.
  - `anon` and cross-user access are completely blocked.
- **Return Notification Trigger:**
  - `trg_loans_notify_next_reservation` fires `after update of returned_on on loans` only `when (old.returned_on is null and new.returned_on is not null)`.
  - Calls `notify_next_reservation_on_return()` (`SECURITY DEFINER`, `set search_path = public`), which locks the earliest eligible `'pending'` reservation for `new.book_id` ordered by `(reserved_on asc, created_at asc, id asc)` using `FOR UPDATE SKIP LOCKED` and updates `status = 'notified'` and `notified_on = now()`.
  - **Database State Only (No Email/Push Sent):** This trigger only updates the database `status` and `notified_on` columns. **No external email or push notification is sent by this project**; an external worker or Supabase Database Webhook subscribing to `status = 'notified'` would be required to deliver real user messages.

---

## 4. `popular-books` Edge Function (`supabase/functions/popular-books/index.ts` & `supabase/config.toml`)

- **Runtime & Routing:** Deno TypeScript Edge Function handling `OPTIONS` (`200`) and `GET` (`200`), and returning HTTP `405` JSON for any other HTTP method.
- **Server-Side Data Aggregation:** Because `loans` is protected by private RLS, the function initializes `@supabase/supabase-js` on the server using `Deno.env.get("SUPABASE_URL")` and `Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")`. It reads `books` (`id, title, author`), paginates `loans` (`book_id`) in 1,000-row pages, counts borrows per book, sorts descending by `borrow_count` (tie-broken alphabetically by `title`), and returns the top 3 items as:
  ```json
  {
    "success": true,
    "data": [
      { "title": "The Guide", "author": "R K Narayan", "borrow_count": 3 }
    ]
  }
  ```
- **CORS & Errors:** Every response (including `405` and `500` structured JSON errors) returns `Access-Control-Allow-Origin: *` and `Access-Control-Allow-Headers: authorization, x-client-info, apikey, content-type` so a standalone `file://` page (`Origin: null`) can call it.
- **CLI Config:** `/supabase/config.toml` sets `verify_jwt = false` under `[functions.popular-books]`.

---

## 5. Standalone Frontend (`index.html`)

- **Zero-Build Single File:** Root `index.html` uses pure HTML, CSS, and vanilla JavaScript only (no React, Next.js, Vite, npm, or dev server required to open it; double-clicking or opening via `file://` works directly).
- **Live Book Catalogue:** Calls `GET ${SUPABASE_URL}/rest/v1/books?select=id,title,author,isbn,published_year,copies_total&order=title.asc` with `SUPABASE_ANON_KEY` (`apikey` header, plus `Authorization: Bearer` when the key is a 3-part JWT `anon` key, or `apikey` alone for `sb_publishable_...` keys). Supports title/author search, clear search, refresh, loading, empty, and error states.
- **Most Popular Books:** Calls `GET ${POPULAR_BOOKS_FUNCTION_URL}` expecting `{ success: true, data: [...] }` (`title`, `author`, `borrow_count`) with loading, empty, and error states.
- **Security & Configuration Status:** Includes `isServiceOrSecretKey()` to block accidental `service_role` JWTs or `sb_secret_` keys in browser code. Configured in `index.html` with the project URL (`https://wcebgcshjmpqoylwukke.supabase.co`), public `anon` key, and `popular-books` Edge Function URL; no mock books or secret keys are included.

---

## 6. Verification & Deployment Status

### A. Code Written
- `migration.sql` (Part 1 corrected SQL migration)
- `migration_002.sql` (Part 2 reservations schema, partial unique index, RLS, trigger, 8 checks)
- `supabase/functions/popular-books/index.ts` and `supabase/config.toml`
- `index.html` (standalone pure HTML/CSS/vanilla JS frontend configured for `https://wcebgcshjmpqoylwukke.supabase.co`)
- `NOTES.md`, `screenshots/README.md`, and `community-library/Community_Library_Migration_Fix.pdf` + `community-library/changes_comparison.md`

*(Note: `package.json`, `vite.config.ts`, `tsconfig.json`, and `src/*` exist solely as the AI Studio environment's container harness and are not part of the standalone `index.html` assignment frontend.)*

### B. Locally Tested (Observed Evidence)
- **SQL (`PGlite` with `pgcrypto` + simulated `auth.uid()`, `anon`, `authenticated` roles):**
  - `migration.sql`: `[1/3]`–`[3/3]` all printed `PASS`; 8 books, 3 members, 8 loans verified.
  - `migration_002.sql`: `[1/8]`–`[8/8]` all printed `PASS` on a fresh database, with `ravi@example.com` pre-linked, and with `asha@example.com` pre-linked; `reservations` ended with `0` rows after rolled-back verification.
  - Adversarial RLS & trigger tests passed: `anon` read `8` books, `0` members, `0` loans, and was blocked from `reservations`; `authenticated` owner read own records, created `'pending'` reservation, cancelled `'pending'` reservation, and was blocked from setting `'notified'`/`'fulfilled'`, mutating `book_id`/`member_id`/`notified_on`, deleting, or cancelling `'notified'` rows; cross-user `SELECT`/`UPDATE` saw `0` rows; return trigger promoted only earliest `'pending'` row and did not re-fire on subsequent edits to an already-returned loan.
- **Edge Function (mocked `Deno.serve`/`Deno.env` + `PGlite`-backed client):**
  - `OPTIONS` returned `200` with `Access-Control-Allow-Origin: *`.
  - `GET` returned `200` with `The Guide` (3), `The White Tiger` (2), `Train to Pakistan` (2).
  - `POST` returned `405`; simulated DB failure returned `500`; missing env vars returned `500`.
- **Frontend (`jsdom` at `file:///app/applet/index.html`):**
  - Verified live-contract mode against a local `PGlite`-backed HTTP server (`Origin: null` CORS), rendering 8 books, 3 popular books, search, clear, and Refresh Data with 0 console errors.

### C. Tested Against a Hosted Supabase Project
- **Part 1 (`migration.sql`):** Executed by the project owner in the hosted Supabase SQL Editor (per user report).
- **Part 2 (`migration_002.sql`) & `popular-books` Edge Function:** Not yet executed or deployed from this workspace (`migration_002.sql` was updated with column-level `INSERT (member_id, book_id)` privileges and expanded `[1/8]`–`[8/8]` checks; hosted execution and live PostgREST/Edge Function tests remain pending).

### D. Actually Deployed
- **NOT DEPLOYED:** `popular-books` Edge Function has **not** been deployed to Supabase Cloud (`supabase` CLI and `SUPABASE_ACCESS_TOKEN` are not present in this sandbox).

---

## 7. Screenshots Folder Status (`screenshots/`)

Currently **missing all 4 required screenshots** (only `screenshots/README.md` is present). Do not generate fake or placeholder images. Capture real screenshots after running against your live Supabase project:

1. **`screenshots/01-migration-pass.png`** — **MISSING**
   - *How to capture:* Paste `migration.sql` into your Supabase Dashboard **SQL Editor**, click **Run**, and capture the output panel showing `[1/3]`, `[2/3]`, and `[3/3]` all reading `PASS`.
2. **`screenshots/02-migration-002-pass.png`** — **MISSING**
   - *How to capture:* Paste `migration_002.sql` into the Supabase **SQL Editor**, click **Run**, and capture the output panel showing `[1/8]` through `[8/8]` all reading `PASS`.
3. **`screenshots/03-popular-books-api.png`** — **MISSING**
   - *How to capture:* After deploying `popular-books` (`npx supabase functions deploy popular-books --no-verify-jwt`), open `https://<YOUR_PROJECT_REF>.supabase.co/functions/v1/popular-books` in a browser or run `GET` in Postman/curl and capture the live `{ "success": true, "data": [...] }` JSON response.
4. **`screenshots/04-frontend-file-protocol.png`** — **MISSING**
   - *How to capture:* Fill in `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `POPULAR_BOOKS_FUNCTION_URL` in root `index.html`, double-click `index.html` so the browser address bar shows `file:///.../index.html`, and capture the page displaying all 8 catalogue books and the top 3 popular books alongside clean DevTools Console/Network tabs.
