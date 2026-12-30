-- =====================================================================
-- Sing by Hearts : 스키마 / 보안 정책 (멱등하게 작성됨, 여러 번 실행해도 안전)
-- 적용 방법: Supabase 대시보드 > SQL Editor 에 전체를 붙여넣고 Run.
-- 실행 전 Table Editor에서 songs, song_issues, profiles 를 CSV로 한 번 내보내 두세요.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. 테이블 (이미 있으면 건너뜀, 컬럼 보강은 아래 alter 로 처리)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  role         text not null default 'member' check (role in ('admin', 'member')),
  nickname     text,
  recent_songs uuid[] not null default '{}',
  created_at   timestamptz not null default now()
);

create table if not exists public.songs (
  song_id        uuid primary key default gen_random_uuid(),
  title          text not null,
  lyrics_content text not null,
  difficulty     int  not null default 1 check (difficulty between 1 and 5),
  youtube_url    text,
  voice_part     text,
  description    text,
  created_by     uuid references public.profiles(id) on delete set null,
  play_count     int  not null default 0,
  average_score  numeric not null default 0,
  created_at     timestamptz not null default now()
);

create table if not exists public.song_issues (
  issue_id      uuid primary key default gen_random_uuid(),
  song_id       uuid not null references public.songs(song_id) on delete cascade,
  issue_content text not null check (char_length(issue_content) between 1 and 500),
  created_at    timestamptz not null default now()
);
create index if not exists song_issues_song_id_idx on public.song_issues(song_id);

-- 기존 테이블에 빠진 컬럼이 있을 때를 대비한 보강 (이미 있으면 무시)
alter table public.songs add column if not exists description   text;
alter table public.songs add column if not exists voice_part    text;
alter table public.songs add column if not exists youtube_url   text;
alter table public.songs add column if not exists play_count    int not null default 0;
alter table public.songs add column if not exists average_score numeric not null default 0;
alter table public.profiles add column if not exists nickname   text;
alter table public.profiles add column if not exists recent_songs uuid[] not null default '{}';

-- ---------------------------------------------------------------------
-- 2. 신규 가입 시 profiles 행 자동 생성 + 기존 사용자 백필
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, nickname)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

insert into public.profiles (id, nickname)
select u.id, coalesce(u.raw_user_meta_data ->> 'full_name', split_part(u.email, '@', 1))
from auth.users u
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 3. 헬퍼 함수: 관리자 여부 (정책에서 재귀 없이 role 을 확인하기 위함)
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'admin'
  );
$$;
revoke execute on function public.is_admin() from public;
grant execute on function public.is_admin() to authenticated;

-- ---------------------------------------------------------------------
-- 4. 수정 요청 개수 제한 (노래당 5개) - 클라이언트가 아닌 DB에서 강제
-- ---------------------------------------------------------------------
create or replace function public.limit_song_issues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (select count(*) from public.song_issues where song_id = new.song_id) >= 5 then
    raise exception 'too many issues for this song';
  end if;
  return new;
end;
$$;

drop trigger if exists limit_song_issues_trg on public.song_issues;
create trigger limit_song_issues_trg
  before insert on public.song_issues
  for each row execute function public.limit_song_issues();

-- 수정 요청 개수만 공개하는 집계 뷰 (내용은 노출하지 않음)
create or replace view public.song_issue_counts as
  select song_id, count(*)::int as issue_count
  from public.song_issues
  group by song_id;

-- ---------------------------------------------------------------------
-- 5. RLS 활성화
-- ---------------------------------------------------------------------
alter table public.profiles    enable row level security;
alter table public.songs       enable row level security;
alter table public.song_issues enable row level security;

-- 예전에 만든 정책(예: "Public Insert" 같은 누구나 허용 정책)은 OR 로 합쳐져 우회 경로가 되므로 모두 제거
do $$
declare r record;
begin
  for r in
    select policyname, tablename from pg_policies
    where schemaname = 'public' and tablename in ('profiles', 'songs', 'song_issues')
  loop
    execute format('drop policy if exists %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6. profiles 정책 : 본인 행만 조회 / 닉네임만 수정 (role, recent_songs 직접 수정 불가)
-- ---------------------------------------------------------------------
drop policy if exists "profiles_select_own_or_admin" on public.profiles;
create policy "profiles_select_own_or_admin" on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists "profiles_update_own_nickname" on public.profiles;
create policy "profiles_update_own_nickname" on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (nickname) on public.profiles to authenticated;

-- ---------------------------------------------------------------------
-- 7. songs 정책 : 누구나 조회 / 로그인 사용자는 등록 / 작성자 또는 관리자만 수정·삭제
--    play_count, average_score 는 클라이언트가 직접 바꿀 수 없음 (record_play 함수로만 변경)
-- ---------------------------------------------------------------------
drop policy if exists "songs_select_all" on public.songs;
create policy "songs_select_all" on public.songs
  for select to anon, authenticated
  using (true);

drop policy if exists "songs_insert_own" on public.songs;
create policy "songs_insert_own" on public.songs
  for insert to authenticated
  with check (created_by = (select auth.uid()));

drop policy if exists "songs_update_owner_or_admin" on public.songs;
create policy "songs_update_owner_or_admin" on public.songs
  for update to authenticated
  using (created_by = (select auth.uid()) or (select public.is_admin()))
  with check (created_by = (select auth.uid()) or (select public.is_admin()));

drop policy if exists "songs_delete_owner_or_admin" on public.songs;
create policy "songs_delete_owner_or_admin" on public.songs
  for delete to authenticated
  using (created_by = (select auth.uid()) or (select public.is_admin()));

revoke all on public.songs from anon, authenticated;
grant select on public.songs to anon, authenticated;
grant insert (title, lyrics_content, difficulty, youtube_url, voice_part, description, created_by)
  on public.songs to authenticated;
grant update (title, lyrics_content, difficulty, youtube_url, voice_part, description)
  on public.songs to authenticated;
grant delete on public.songs to authenticated;

-- ---------------------------------------------------------------------
-- 8. song_issues 정책 : 누구나 등록(트리거가 5개 제한) / 조회·삭제는 해당 노래 작성자·관리자
-- ---------------------------------------------------------------------
drop policy if exists "issues_insert_anyone" on public.song_issues;
create policy "issues_insert_anyone" on public.song_issues
  for insert to anon, authenticated
  with check (true);

drop policy if exists "issues_select_owner_or_admin" on public.song_issues;
create policy "issues_select_owner_or_admin" on public.song_issues
  for select to authenticated
  using (exists (
    select 1 from public.songs s
    where s.song_id = song_issues.song_id
      and (s.created_by = (select auth.uid()) or (select public.is_admin()))
  ));

drop policy if exists "issues_delete_owner_or_admin" on public.song_issues;
create policy "issues_delete_owner_or_admin" on public.song_issues
  for delete to authenticated
  using (exists (
    select 1 from public.songs s
    where s.song_id = song_issues.song_id
      and (s.created_by = (select auth.uid()) or (select public.is_admin()))
  ));

revoke all on public.song_issues from anon, authenticated;
grant insert (song_id, issue_content) on public.song_issues to anon, authenticated;
grant select, delete on public.song_issues to authenticated;

grant select on public.song_issue_counts to anon, authenticated;

-- ---------------------------------------------------------------------
-- 9. 게임 결과 반영 함수 (security definer 이지만 입력값을 검증)
-- ---------------------------------------------------------------------
create or replace function public.record_play(p_song_id uuid, p_score int)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_score is null or p_score < 0 or p_score > 100 then
    raise exception 'invalid score';
  end if;

  -- average_score 컬럼이 double precision 이면 round(double, int) 가 없어 실패하므로 numeric 으로 캐스팅
  update public.songs
     set average_score = round(((average_score * play_count + p_score)::numeric) / (play_count + 1), 2),
         play_count    = play_count + 1
   where song_id = p_song_id;

  if not found then
    raise exception 'song not found';
  end if;
end;
$$;

create or replace function public.touch_recent_song(p_song_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (select auth.uid()) is null then
    return;
  end if;

  -- 최근 연습 목록: 맨 앞에 추가, 중복 제거, 최대 10개
  -- recent_songs 는 uuid[] 이므로 text 로 바꾸지 말고 uuid 끼리 비교
  update public.profiles p
     set recent_songs = (
       array[p_song_id] ||
       coalesce(array(select x from unnest(p.recent_songs) as x where x <> p_song_id), '{}'::uuid[])
     )[1:10]
   where p.id = (select auth.uid());
end;
$$;

revoke execute on function public.record_play(uuid, int) from public;
grant execute on function public.record_play(uuid, int) to anon, authenticated;

revoke execute on function public.touch_recent_song(uuid) from public;
grant execute on function public.touch_recent_song(uuid) to authenticated;

revoke execute on function public.handle_new_user() from public, anon, authenticated;
revoke execute on function public.limit_song_issues() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 10. 관리자 지정 (본인 계정 uuid 를 넣어 한 번만 실행)
--     select id, nickname from public.profiles;  로 id 확인 후:
-- update public.profiles set role = 'admin' where id = '여기에-본인-UUID';
-- ---------------------------------------------------------------------

-- PostgREST가 새 함수를 인식하도록 스키마 캐시 갱신 (404 방지)
notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------
-- 11. 정리 (새 코드 배포 후 실행): 예전 함수가 남아 있으면 삭제
--     아래 쿼리로 목록 확인 후, 필요한 것만 drop 하세요.
--     select proname, oidvectortypes(proargtypes) from pg_proc
--      where pronamespace = 'public'::regnamespace;
--     예) drop function if exists public.increment_play_count();
--         drop function if exists public.update_song_stats(uuid, int);
-- ---------------------------------------------------------------------
