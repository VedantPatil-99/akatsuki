-- Akatsuki Canvas initial Supabase schema, RLS policies, hybrid search RPC, and storage buckets.
-- Safe to run in the Supabase Dashboard SQL Editor or via `supabase db push`.

-- 1. Extensions
create extension if not exists vector with schema extensions;

-- 2. Custom types
do $$
begin
  if not exists (
    select 1
    from pg_type t
    join pg_namespace n on n.oid = t.typnamespace
    where t.typname = 'scribble_job_status'
      and n.nspname = 'public'
  ) then
    create type public.scribble_job_status as enum (
      'pending',
      'processing',
      'rendering',
      'uploading',
      'ready',
      'failed'
    );
  end if;
end
$$;

-- 3. Tables
create table if not exists public.profiles (
  id uuid not null primary key references auth.users(id) on delete cascade,
  email text,
  is_anonymous boolean default false,
  created_at timestamptz default now()
);

create table if not exists public.canvases (
  id uuid not null default gen_random_uuid() primary key,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text default 'Untitled Canvas',
  snapshot jsonb,
  last_modified timestamptz default now()
);

create table if not exists public.documents (
  id uuid not null default gen_random_uuid() primary key,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  filename text not null,
  file_path text not null,
  status text default 'processing' check (status in ('processing', 'ready', 'failed')),
  created_at timestamptz default now()
);

create table if not exists public.document_sections (
  id uuid not null default gen_random_uuid() primary key,
  document_id uuid not null references public.documents(id) on delete cascade,
  content text not null,
  metadata jsonb,
  embedding extensions.vector(1536),
  fts tsvector generated always as (to_tsvector('english', content)) stored
);

create table if not exists public.document_assets (
  id uuid not null default gen_random_uuid() primary key,
  document_id uuid not null references public.documents(id) on delete cascade,
  asset_type text not null check (asset_type in ('image', 'url')),
  content text not null,
  metadata jsonb default '{}'::jsonb,
  page_number integer,
  created_at timestamptz default now()
);

create table if not exists public.scribble_jobs (
  id uuid not null default gen_random_uuid() primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  source_document_id uuid not null references public.documents(id) on delete cascade,
  status public.scribble_job_status default 'pending',
  pdf_url text,
  error_message text,
  metadata jsonb,
  created_at timestamptz default now(),
  completed_at timestamptz
);

create table if not exists public.scribble_notes (
  id uuid not null default gen_random_uuid() primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  job_id uuid references public.scribble_jobs(id) on delete set null,
  source_document_id uuid references public.documents(id) on delete cascade,
  pdf_url text not null,
  page_count integer,
  tags text[],
  metadata jsonb,
  created_at timestamptz default now()
);

-- 4. Indexes (FKs, RLS filter columns, vector HNSW, and full-text GIN)
create index if not exists canvases_user_id_idx
  on public.canvases using btree (user_id);

create index if not exists documents_user_id_idx
  on public.documents using btree (user_id);

create index if not exists document_sections_document_id_idx
  on public.document_sections using btree (document_id);

create index if not exists document_sections_embedding_idx
  on public.document_sections using hnsw (embedding extensions.vector_cosine_ops);

create index if not exists document_sections_fts_idx
  on public.document_sections using gin (fts);

create index if not exists idx_document_assets_document_id
  on public.document_assets using btree (document_id);

create index if not exists scribble_jobs_user_id_idx
  on public.scribble_jobs using btree (user_id);

create index if not exists scribble_jobs_source_document_id_idx
  on public.scribble_jobs using btree (source_document_id);

create index if not exists scribble_notes_user_id_idx
  on public.scribble_notes using btree (user_id);

create index if not exists scribble_notes_job_id_idx
  on public.scribble_notes using btree (job_id);

create index if not exists scribble_notes_source_document_id_idx
  on public.scribble_notes using btree (source_document_id);

-- 5. Functions and triggers
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (tg_op = 'INSERT') then
    insert into public.profiles (id, email, is_anonymous)
    values (
      new.id,
      new.email,
      coalesce(
        (new.raw_user_meta_data ->> 'is_anonymous')::boolean,
        new.is_anonymous,
        false
      )
    )
    on conflict (id) do update
    set email = excluded.email,
        is_anonymous = excluded.is_anonymous;
  elsif (tg_op = 'UPDATE') then
    update public.profiles
    set email = new.email,
        is_anonymous = coalesce(
          (new.raw_user_meta_data ->> 'is_anonymous')::boolean,
          new.is_anonymous,
          false
        )
    where id = new.id;
  end if;

  return new;
end;
$$;

revoke execute on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert or update on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.enforce_guest_upload_limit()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_is_guest boolean;
  v_doc_count integer;
begin
  -- Lock the user's profile row to serialize concurrent uploads from the same guest
  select is_anonymous into v_is_guest
  from public.profiles
  where id = new.user_id
  for update;

  if v_is_guest = true then
    select count(*) into v_doc_count
    from public.documents
    where user_id = new.user_id;

    if v_doc_count >= 1 then
      raise exception 'Guest users are limited to 1 document upload.';
    end if;
  end if;

  return new;
end;
$$;

revoke execute on function public.enforce_guest_upload_limit() from public, anon, authenticated;

drop trigger if exists check_guest_limit_before_insert on public.documents;
create trigger check_guest_limit_before_insert
  before insert on public.documents
  for each row execute function public.enforce_guest_upload_limit();

create or replace function public.update_last_modified_column()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.last_modified = now();
  return new;
end;
$$;

revoke execute on function public.update_last_modified_column() from public, anon, authenticated;

drop trigger if exists update_canvases_modtime on public.canvases;
create trigger update_canvases_modtime
  before update on public.canvases
  for each row execute function public.update_last_modified_column();

create or replace function public.match_documents_hybrid(
  query_embedding extensions.vector,
  query_text text,
  match_count integer,
  p_user_id uuid
)
returns table (
  id uuid,
  content text,
  metadata jsonb,
  similarity double precision
)
language plpgsql
set search_path = public, extensions
as $$
begin
  return query
  with semantic_search as (
    select
      ds.id,
      ds.content,
      ds.metadata,
      row_number() over (order by ds.embedding <=> query_embedding) as semantic_rank
    from public.document_sections as ds
    join public.documents as d on d.id = ds.document_id
    where d.user_id = p_user_id
    limit match_count
  ),
  keyword_search as (
    select
      ds.id,
      ds.content,
      ds.metadata,
      row_number() over (
        order by ts_rank_cd(ds.fts, websearch_to_tsquery('english', query_text)) desc
      ) as keyword_rank
    from public.document_sections as ds
    join public.documents as d on d.id = ds.document_id
    where d.user_id = p_user_id
      and ds.fts @@ websearch_to_tsquery('english', query_text)
    limit match_count
  )
  select
    coalesce(semantic_search.id, keyword_search.id) as id,
    coalesce(semantic_search.content, keyword_search.content) as content,
    coalesce(semantic_search.metadata, keyword_search.metadata) as metadata,
    (
      coalesce(1.0 / (60 + semantic_search.semantic_rank), 0.0) +
      coalesce(1.0 / (60 + keyword_search.keyword_rank), 0.0)
    )::double precision as similarity
  from semantic_search
  full outer join keyword_search on semantic_search.id = keyword_search.id
  order by similarity desc
  limit match_count;
end;
$$;

revoke execute on function public.match_documents_hybrid(extensions.vector, text, integer, uuid) from public, anon;
grant execute on function public.match_documents_hybrid(extensions.vector, text, integer, uuid) to authenticated, service_role;

-- 6. Row Level Security and least-privilege grants
alter table public.profiles enable row level security;
alter table public.canvases enable row level security;
alter table public.documents enable row level security;
alter table public.document_sections enable row level security;
alter table public.document_assets enable row level security;
alter table public.scribble_jobs enable row level security;
alter table public.scribble_notes enable row level security;

revoke all on table
  public.profiles,
  public.canvases,
  public.documents,
  public.document_sections,
  public.document_assets,
  public.scribble_jobs,
  public.scribble_notes
from anon, authenticated;

grant select, update on table public.profiles to authenticated;
grant select, insert, update, delete on table public.canvases to authenticated;
grant select, insert, delete on table public.documents to authenticated;
grant select, delete on table public.document_sections to authenticated;
grant select on table public.document_assets to authenticated;
grant select, insert, update on table public.scribble_jobs to authenticated;
grant select on table public.scribble_notes to authenticated;

-- profiles
drop policy if exists "Users can view own profile" on public.profiles;
create policy "Users can view own profile"
  on public.profiles for select
  to authenticated
  using ((select auth.uid()) = id);

drop policy if exists "Users can update own profile" on public.profiles;
create policy "Users can update own profile"
  on public.profiles for update
  to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

-- canvases
drop policy if exists "Users can CRUD own canvases" on public.canvases;
drop policy if exists "Users can view own canvases" on public.canvases;
create policy "Users can view own canvases"
  on public.canvases for select
  to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Users can insert own canvases" on public.canvases;
create policy "Users can insert own canvases"
  on public.canvases for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

drop policy if exists "Users can update own canvases" on public.canvases;
create policy "Users can update own canvases"
  on public.canvases for update
  to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

drop policy if exists "Users can delete own canvases" on public.canvases;
create policy "Users can delete own canvases"
  on public.canvases for delete
  to authenticated
  using ((select auth.uid()) = user_id);

-- documents
drop policy if exists "Users can view own documents" on public.documents;
create policy "Users can view own documents"
  on public.documents for select
  to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Users can insert own documents" on public.documents;
create policy "Users can insert own documents"
  on public.documents for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

drop policy if exists "Users can delete own documents" on public.documents;
create policy "Users can delete own documents"
  on public.documents for delete
  to authenticated
  using ((select auth.uid()) = user_id);

-- document_sections
drop policy if exists "Users can view sections of their documents" on public.document_sections;
create policy "Users can view sections of their documents"
  on public.document_sections for select
  to authenticated
  using (
    exists (
      select 1
      from public.documents
      where documents.id = document_sections.document_id
        and documents.user_id = (select auth.uid())
    )
  );

drop policy if exists "Users can delete sections of their documents" on public.document_sections;
create policy "Users can delete sections of their documents"
  on public.document_sections for delete
  to authenticated
  using (
    exists (
      select 1
      from public.documents
      where documents.id = document_sections.document_id
        and documents.user_id = (select auth.uid())
    )
  );

-- document_assets
drop policy if exists "Users can view their own document assets" on public.document_assets;
create policy "Users can view their own document assets"
  on public.document_assets for select
  to authenticated
  using (
    exists (
      select 1
      from public.documents
      where documents.id = document_assets.document_id
        and documents.user_id = (select auth.uid())
    )
  );

-- scribble_jobs
drop policy if exists "Users can view their own scribble jobs" on public.scribble_jobs;
create policy "Users can view their own scribble jobs"
  on public.scribble_jobs for select
  to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Users can insert their own scribble jobs" on public.scribble_jobs;
create policy "Users can insert their own scribble jobs"
  on public.scribble_jobs for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

drop policy if exists "Users can update their own scribble jobs" on public.scribble_jobs;
create policy "Users can update their own scribble jobs"
  on public.scribble_jobs for update
  to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

-- scribble_notes
drop policy if exists "Users can view their own scribble notes" on public.scribble_notes;
create policy "Users can view their own scribble notes"
  on public.scribble_notes for select
  to authenticated
  using ((select auth.uid()) = user_id);

-- 7. Storage buckets and object policies
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  (
    'documents',
    'documents',
    false,
    52428800,
    array[
      'application/pdf',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'application/msword',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      'application/vnd.ms-powerpoint',
      'text/plain',
      'text/html',
      'application/epub+zip',
      'image/jpeg',
      'image/png',
      'image/webp'
    ]
  ),
  (
    'extracted_assets',
    'extracted_assets',
    true,
    52428800,
    array['image/*']
  ),
  (
    'scribble-notes',
    'scribble-notes',
    true,
    null,
    null
  )
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Allow authenticated reads" on storage.objects;
create policy "Allow authenticated reads"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'documents'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists "Allow authenticated uploads" on storage.objects;
create policy "Allow authenticated uploads"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'documents'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and lower(storage.extension(name)) = any (
      array['pdf', 'pptx', 'docx', 'txt', 'html', 'htm', 'epub', 'png', 'jpg', 'jpeg', 'webp']
    )
  );

drop policy if exists "Allow authenticated updates" on storage.objects;
create policy "Allow authenticated updates"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'documents'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  )
  with check (
    bucket_id = 'documents'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists "Allow authenticated deletes" on storage.objects;
create policy "Allow authenticated deletes"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'documents'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );
