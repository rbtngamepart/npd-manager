-- =====================================================================
-- 게임파트 NPD 관리 사이트 — Supabase 스키마
-- Supabase 대시보드 > SQL Editor 에 전체를 붙여넣고 [Run] 하세요.
-- (처음 한 번만 실행. 다시 실행해도 안전하도록 작성되어 있습니다.)
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1. 사용자 프로필
--    approved      : 관리자가 승인해야 사이트를 볼 수 있음
--    is_game_part  : 게임파트 = 모든 프로젝트 편집 가능
--    is_admin      : 사용자 승인/권한 관리
--    ※ 가장 먼저 가입한 사람이 자동으로 관리자 + 게임파트가 됩니다.
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id           uuid primary key references auth.users on delete cascade,
  email        text not null,
  name         text,
  department   text,
  approved     boolean not null default false,
  is_game_part boolean not null default false,
  is_admin     boolean not null default false,
  created_at   timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  first_user boolean;
begin
  select not exists (select 1 from public.profiles) into first_user;
  insert into public.profiles (id, email, name, department, approved, is_game_part, is_admin)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)),
    case when first_user then '게임파트' else null end,
    first_user, first_user, first_user
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- 권한 확인용 함수 -------------------------------------------------------
create or replace function public.is_approved()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select approved from public.profiles where id = auth.uid()), false)
$$;

create or replace function public.is_game_part()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select approved and is_game_part from public.profiles where id = auth.uid()), false)
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select approved and is_admin from public.profiles where id = auth.uid()), false)
$$;

-- 관리자가 아닌 사람은 자기 권한 칸(approved/is_game_part/is_admin)을 바꿀 수 없게
create or replace function public.protect_profile_flags()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    new.approved     := old.approved;
    new.is_game_part := old.is_game_part;
    new.is_admin     := old.is_admin;
    new.email        := old.email;
  end if;
  return new;
end $$;

drop trigger if exists profiles_protect_flags on public.profiles;
create trigger profiles_protect_flags
  before update on public.profiles
  for each row execute function public.protect_profile_flags();

-- ---------------------------------------------------------------------
-- 2. 프로젝트  (시트의 '전체 프로젝트 조망' 한 줄 = 프로젝트 하나)
-- ---------------------------------------------------------------------
create table if not exists public.projects (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  category    text,                       -- 유형 (오리지널게임, 콜라보 등)
  description text,
  start_date  date,                       -- 프로젝트 1주차 시작일
  pm_id       uuid references public.profiles(id) on delete set null,
  pm_status   text check (pm_status in ('green','yellow','red')),
  pm_memo     text,
  archived    boolean not null default false,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- 프로젝트별 추가 편집자 (타부서에 프로젝트 단위로 편집 권한 부여)
create table if not exists public.project_members (
  project_id uuid not null references public.projects on delete cascade,
  user_id    uuid not null references public.profiles on delete cascade,
  role       text not null default 'editor' check (role in ('editor')),
  added_at   timestamptz not null default now(),
  primary key (project_id, user_id)
);

create or replace function public.can_edit_project(pid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_game_part()
      or (public.is_approved() and exists (
            select 1 from public.project_members m
            where m.project_id = pid and m.user_id = auth.uid()))
$$;

-- ---------------------------------------------------------------------
-- 3. 단계  (시트의 'NPD 상세 양식' + 'PM 프로젝트 진행관리' 한 줄)
--    날짜가 원본이고, 주차는 화면에서 프로젝트 시작일 기준으로 자동 계산
-- ---------------------------------------------------------------------
create table if not exists public.stages (
  id           uuid primary key default gen_random_uuid(),
  project_id   uuid not null references public.projects on delete cascade,
  sort_order   int  not null default 0,
  name         text not null,
  department   text,
  related_departments text[] not null default '{}',  -- 연관부서 (함께 검토·협업)
  description  text,
  plan_start   date,
  plan_end     date,
  actual_start date,
  expected_end date,
  actual_end   date,
  progress     int  not null default 0 check (progress between 0 and 100),
  pm_status    text check (pm_status in ('green','yellow','red')),
  issue        text,          -- 이슈 / 결정 필요사항
  next_action  text,          -- 다음 액션
  assignee     text,          -- 담당 / 협의 대상
  needs_check  boolean not null default false,  -- 확인 필요
  skipped      boolean not null default false,  -- 이번 프로젝트에서 미사용 단계
  updated_at   timestamptz not null default now(),
  updated_by   uuid references public.profiles(id) on delete set null default auth.uid()
);
create index if not exists stages_project_idx on public.stages(project_id, sort_order);
-- (이미 만든 DB에 연관부서 칸 추가)
alter table public.stages add column if not exists related_departments text[] not null default '{}';
create index if not exists stages_related_idx on public.stages using gin(related_departments);
-- (부서별 역할: {"게임파트":"주관","운영팀":"의견 청취"})
alter table public.stages add column if not exists dept_roles jsonb not null default '{}'::jsonb;

-- ---------------------------------------------------------------------
-- 4. 진행 기록 (누적 메모)  — 단계가 삭제돼도 기록은 남김
-- ---------------------------------------------------------------------
create table if not exists public.stage_logs (
  id          uuid primary key default gen_random_uuid(),
  project_id  uuid not null references public.projects on delete cascade,
  stage_id    uuid references public.stages on delete set null,
  stage_name  text,
  kind        text not null default 'memo' check (kind in ('memo','issue','decision','change')),
  body        text not null,
  author_id   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create index if not exists stage_logs_stage_idx on public.stage_logs(stage_id, created_at desc);
create index if not exists stage_logs_project_idx on public.stage_logs(project_id, created_at desc);

-- 일정이 바뀌면 자동으로 '변경' 기록을 남김
create or replace function public.log_stage_changes()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  msgs text[] := '{}';
  f text := 'MM/DD';
begin
  -- 관리자 부서명 일괄 변경 중에는 기록 생략
  if coalesce(current_setting('npd.skip_log', true), '') = 'on' then
    new.updated_at := now();
    return new;
  end if;
  if new.plan_start is distinct from old.plan_start or new.plan_end is distinct from old.plan_end then
    msgs := msgs || format('계획 %s~%s → %s~%s',
      coalesce(to_char(old.plan_start, f), '-'), coalesce(to_char(old.plan_end, f), '-'),
      coalesce(to_char(new.plan_start, f), '-'), coalesce(to_char(new.plan_end, f), '-'));
  end if;
  if new.expected_end is distinct from old.expected_end then
    msgs := msgs || format('예상 완료 %s → %s',
      coalesce(to_char(old.expected_end, f), '-'), coalesce(to_char(new.expected_end, f), '-'));
  end if;
  if new.actual_start is distinct from old.actual_start and new.actual_start is not null then
    msgs := msgs || format('실제 시작 %s', to_char(new.actual_start, f));
  end if;
  if new.actual_end is distinct from old.actual_end and new.actual_end is not null then
    msgs := msgs || format('완료 처리 %s', to_char(new.actual_end, f));
  end if;
  if new.pm_status is distinct from old.pm_status then
    msgs := msgs || format('PM 판단 %s → %s',
      coalesce(old.pm_status, '없음'), coalesce(new.pm_status, '없음'));
  end if;
  if new.department is distinct from old.department then
    msgs := msgs || format('담당부서 %s → %s', coalesce(old.department, '-'), coalesce(new.department, '-'));
  end if;
  if new.related_departments is distinct from old.related_departments then
    msgs := msgs || format('연관부서 %s',
      coalesce(nullif(array_to_string(new.related_departments, ', '), ''), '없음'));
  end if;
  if new.dept_roles is distinct from old.dept_roles then
    msgs := msgs || format('역할 %s', coalesce(
      (select string_agg(k || ' ' || (v #>> '{}'), ', ' order by k) from jsonb_each(new.dept_roles) as x(k, v)), '없음'));
  end if;
  if array_length(msgs, 1) > 0 then
    insert into public.stage_logs (project_id, stage_id, stage_name, kind, body, author_id)
    values (new.project_id, new.id, new.name, 'change', array_to_string(msgs, ' · '), auth.uid());
  end if;
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;

drop trigger if exists stages_log_changes on public.stages;
create trigger stages_log_changes
  before update on public.stages
  for each row execute function public.log_stage_changes();

create or replace function public.touch_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.projects set updated_at = now()
  where id = coalesce(new.project_id, old.project_id);
  return null;
end $$;

drop trigger if exists stages_touch_project on public.stages;
create trigger stages_touch_project
  after insert or update or delete on public.stages
  for each row execute function public.touch_project();

-- ---------------------------------------------------------------------
-- 5. 단계 템플릿
--    stages: [{"name","department","description","start_week","weeks","skipped"}]
-- ---------------------------------------------------------------------
create table if not exists public.templates (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  description text,
  stages      jsonb not null default '[]'::jsonb,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 6. 접근 권한 (Row Level Security)
--    - 승인된 사용자: 전체 열람
--    - 게임파트: 모든 프로젝트 생성/편집
--    - 타부서: 멤버로 추가된 프로젝트만 편집
-- ---------------------------------------------------------------------
alter table public.profiles        enable row level security;
alter table public.projects        enable row level security;
alter table public.project_members enable row level security;
alter table public.stages          enable row level security;
alter table public.stage_logs      enable row level security;
alter table public.templates       enable row level security;

drop policy if exists "profiles read"   on public.profiles;
drop policy if exists "profiles update" on public.profiles;
create policy "profiles read"   on public.profiles for select using (id = auth.uid() or public.is_approved());
create policy "profiles update" on public.profiles for update using (id = auth.uid() or public.is_admin());

drop policy if exists "projects read"   on public.projects;
drop policy if exists "projects insert" on public.projects;
drop policy if exists "projects update" on public.projects;
drop policy if exists "projects delete" on public.projects;
create policy "projects read"   on public.projects for select using (public.is_approved());
create policy "projects insert" on public.projects for insert with check (public.is_game_part());
create policy "projects update" on public.projects for update using (public.can_edit_project(id));
create policy "projects delete" on public.projects for delete using (public.is_game_part());

drop policy if exists "members read"  on public.project_members;
drop policy if exists "members write" on public.project_members;
create policy "members read"  on public.project_members for select using (public.is_approved());
create policy "members write" on public.project_members for all
  using (public.is_game_part()) with check (public.is_game_part());

drop policy if exists "stages read"  on public.stages;
drop policy if exists "stages write" on public.stages;
create policy "stages read"  on public.stages for select using (public.is_approved());
create policy "stages write" on public.stages for all
  using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));

drop policy if exists "logs read"   on public.stage_logs;
drop policy if exists "logs insert" on public.stage_logs;
drop policy if exists "logs delete" on public.stage_logs;
create policy "logs read"   on public.stage_logs for select using (public.is_approved());
create policy "logs insert" on public.stage_logs for insert
  with check (public.can_edit_project(project_id) and author_id = auth.uid());
create policy "logs delete" on public.stage_logs for delete
  using (author_id = auth.uid() and kind <> 'change');

drop policy if exists "templates read"  on public.templates;
drop policy if exists "templates write" on public.templates;
create policy "templates read"  on public.templates for select using (public.is_approved());
create policy "templates write" on public.templates for all
  using (public.is_game_part()) with check (public.is_game_part());

-- ---------------------------------------------------------------------
-- 7. 기본 템플릿 (기존 'NPD 상세 양식' 기준)
--    ※ 시트에서 확인된 단계만 넣었습니다. 나머지 단계(매장 테스트, 출시 후 관리 등)는
--      프로젝트 화면의 [시트에서 가져오기]로 붙여넣은 뒤 [템플릿으로 저장] 하세요.
-- ---------------------------------------------------------------------
insert into public.templates (name, description, stages)
select '오리지널게임 개발 (공모전형)', 'NPD 상세 양식 기준 · 공모전 기반 기획', '[
  {"name":"공모전 기획(공모전형)","department":"게임파트","description":"공모전 기획 확정, 모집 요강·제출 기준 정리 및 홍보 준비","start_week":1,"weeks":2},
  {"name":"공모전 진행(제안 접수)","department":"게임파트","description":"외부 제안 접수 및 문의 대응, 접수 현황 관리","start_week":3,"weeks":4},
  {"name":"공모전 종료(평가·검수·발표)","department":"게임파트","description":"접수작 평가, 규칙·구성 검수, 최종 선정 및 합격자 발표","start_week":7,"weeks":3},
  {"name":"공모전 종료 결과 다듬기","department":"게임파트","description":"선정작의 규칙·구성·핵심 재미를 정리하고 내부 개발 가능한 형태로 보완","start_week":10,"weeks":1},
  {"name":"게임 개발","department":"게임파트","description":"프로토타입 제작, 내부 테스트, 룰 수정, 밸런스 조정 및 최종 규칙 확정","start_week":11,"weeks":8},
  {"name":"제품화 검증","department":"게임파트","description":"구성품 사양, 샘플, 규칙·제품 표기 및 실제 생산 가능성을 검증하고, 구매물류팀과 협의할 소재·생산 방식·요구 스펙의 기준을 정리","start_week":19,"weeks":4},
  {"name":"베타 타입 제작(고객 플레이 용)","department":"게임파트","description":"고객 및 매장 테스트 플레이에 사용할 베타타입 제작","start_week":21,"weeks":2}
]'::jsonb
where not exists (select 1 from public.templates where name = '오리지널게임 개발 (공모전형)');

insert into public.templates (name, description, stages)
select '오리지널게임 개발 (직접기획형)', 'NPD 상세 양식 기준 · 직접 기획', '[
  {"name":"직접 기획(직접기획형)","department":"게임파트","description":"직접 기획형 프로젝트 선택 시 진행 (기간은 프로젝트에 맞게 입력)","start_week":1,"weeks":null},
  {"name":"게임 개발","department":"게임파트","description":"프로토타입 제작, 내부 테스트, 룰 수정, 밸런스 조정 및 최종 규칙 확정","start_week":null,"weeks":8},
  {"name":"제품화 검증","department":"게임파트","description":"구성품 사양, 샘플, 규칙·제품 표기 및 실제 생산 가능성을 검증하고, 구매물류팀과 협의할 소재·생산 방식·요구 스펙의 기준을 정리","start_week":null,"weeks":4},
  {"name":"베타 타입 제작(고객 플레이 용)","department":"게임파트","description":"고객 및 매장 테스트 플레이에 사용할 베타타입 제작","start_week":null,"weeks":2}
]'::jsonb
where not exists (select 1 from public.templates where name = '오리지널게임 개발 (직접기획형)');

-- ---------------------------------------------------------------------
-- 부서 목록 (관리자가 사이트의 [사용자 관리 > 부서] 탭에서 관리)
-- ---------------------------------------------------------------------
create table if not exists public.departments (
  id         uuid primary key default gen_random_uuid(),
  name       text not null unique,
  sort_order int  not null default 0,
  created_at timestamptz not null default now()
);

alter table public.departments enable row level security;
drop policy if exists "departments read"  on public.departments;
drop policy if exists "departments write" on public.departments;
create policy "departments read"  on public.departments for select using (public.is_approved());
create policy "departments write" on public.departments for all
  using (public.is_admin()) with check (public.is_admin());

-- 지금까지 쓰인 부서명을 목록으로 옮겨 담기 (처음 한 번)
insert into public.departments (name, sort_order)
select name, (row_number() over (order by case when name = '게임파트' then 0 else 1 end, name))::int - 1
from (
  select '게임파트' as name
  union select '구매물류팀'
  union select btrim(department) from public.stages where coalesce(btrim(department), '') <> ''
  union select btrim(unnest(related_departments)) from public.stages
  union select btrim(department) from public.profiles where coalesce(btrim(department), '') <> ''
) x
where coalesce(name, '') <> ''
on conflict (name) do nothing;

-- 부서명 변경 / 합치기: 단계(담당·연관), 사용자, 템플릿에 한 번에 반영
create or replace function public.rename_department(old_name text, new_name text)
returns void language plpgsql security definer set search_path = public as $$
declare
  n text := btrim(coalesce(new_name, ''));
begin
  if not public.is_admin() then
    raise exception '관리자만 부서명을 바꿀 수 있습니다';
  end if;
  if n = '' then
    raise exception '새 부서명을 입력하세요';
  end if;
  if old_name = n then
    return;
  end if;

  perform set_config('npd.skip_log', 'on', true);

  if exists (select 1 from public.departments where name = n) then
    delete from public.departments where name = old_name;          -- 합치기
  else
    update public.departments set name = n where name = old_name;  -- 이름 변경
    if not found then
      insert into public.departments (name, sort_order)
      values (n, coalesce((select max(sort_order) + 1 from public.departments), 0));
    end if;
  end if;

  update public.stages set department = n where department = old_name;
  update public.stages
     set related_departments = array_remove(
           array(select distinct x from unnest(array_replace(related_departments, old_name, n)) as x),
           department)
   where old_name = any(related_departments);
  update public.stages
     set related_departments = array_remove(related_departments, department)
   where department = n and n = any(related_departments);
  update public.profiles set department = n where department = old_name;

  update public.templates t
     set stages = coalesce((
       select jsonb_agg(
                (case when e->>'department' = old_name then jsonb_set(e, '{department}', to_jsonb(n)) else e end)
                || case when jsonb_typeof(e->'related_departments') = 'array' then
                     jsonb_build_object('related_departments', (
                       select coalesce(jsonb_agg(distinct case when r = old_name then n else r end), '[]'::jsonb)
                       from jsonb_array_elements_text(e->'related_departments') as r
                       where (case when r = old_name then n else r end)
                             is distinct from (case when e->>'department' = old_name then n else e->>'department' end)))
                   else '{}'::jsonb end
                order by ord)
       from jsonb_array_elements(t.stages) with ordinality as x(e, ord)
     ), '[]'::jsonb)
   where t.stages::text like '%' || old_name || '%';

  -- 부서별 역할의 부서 이름도 변경 (합치는 경우 기존 역할 유지)
  update public.stages
     set dept_roles = jsonb_build_object(n, dept_roles->old_name) || (dept_roles - old_name)
   where dept_roles ? old_name;
  update public.templates t
     set stages = coalesce((
       select jsonb_agg(
                case when jsonb_typeof(e->'dept_roles') = 'object' and (e->'dept_roles') ? old_name
                     then jsonb_set(e, '{dept_roles}', jsonb_build_object(n, e->'dept_roles'->old_name) || ((e->'dept_roles') - old_name))
                     else e end
                order by ord)
       from jsonb_array_elements(t.stages) with ordinality as x(e, ord)
     ), '[]'::jsonb)
   where t.stages::text like '%' || old_name || '%';

  perform set_config('npd.skip_log', 'off', true);
end $$;

-- ---------------------------------------------------------------------
-- 초대 (관리자가 미리 등록한 메일은 첫 로그인 때 바로 승인)
-- ---------------------------------------------------------------------
create table if not exists public.invites (
  email        text primary key,                 -- 소문자로 저장
  name         text,
  department   text,
  is_game_part boolean not null default false,
  is_admin     boolean not null default false,
  project_ids  uuid[]  not null default '{}',    -- 편집자로 추가할 프로젝트
  invited_by   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at   timestamptz not null default now(),
  used_at      timestamptz,                      -- 실제로 로그인(가입)한 시각
  user_id      uuid references public.profiles(id) on delete set null
);

alter table public.invites enable row level security;
drop policy if exists "invites admin" on public.invites;
create policy "invites admin" on public.invites for all
  using (public.is_admin()) with check (public.is_admin());

-- 이메일은 항상 소문자·공백 제거
create or replace function public.normalize_invite()
returns trigger language plpgsql as $$
begin
  new.email := lower(btrim(new.email));
  return new;
end $$;

drop trigger if exists invites_normalize on public.invites;
create trigger invites_normalize
  before insert or update on public.invites
  for each row execute function public.normalize_invite();

-- 첫 로그인(가입) 때: 초대가 있으면 바로 승인 + 부서·권한·프로젝트 적용
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  first_user boolean;
  inv public.invites%rowtype;
begin
  select not exists (select 1 from public.profiles) into first_user;
  select * into inv from public.invites where email = lower(btrim(new.email));

  insert into public.profiles (id, email, name, department, approved, is_game_part, is_admin)
  values (
    new.id,
    new.email,
    coalesce(nullif(btrim(inv.name), ''), new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)),
    case when first_user then coalesce(inv.department, '게임파트') else inv.department end,
    first_user or inv.email is not null,
    first_user or coalesce(inv.is_game_part, false),
    first_user or coalesce(inv.is_admin, false)
  )
  on conflict (id) do nothing;

  if inv.email is not null then
    insert into public.project_members (project_id, user_id)
    select p.id, new.id from public.projects p where p.id = any(inv.project_ids)
    on conflict do nothing;
    update public.invites set used_at = now(), user_id = new.id where email = inv.email;
  end if;
  return new;
end $$;

-- 이미 로그인해서 '승인 대기' 중인 사람을 초대하면 즉시 적용
create or replace function public.apply_invite_to_existing()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pid uuid;
begin
  select id into pid from public.profiles where lower(email) = new.email;
  if pid is null then
    return new;
  end if;
  update public.profiles
     set approved     = true,
         department   = coalesce(new.department, department),
         name         = coalesce(nullif(btrim(new.name), ''), name),
         is_game_part = is_game_part or new.is_game_part,
         is_admin     = is_admin or new.is_admin
   where id = pid;
  insert into public.project_members (project_id, user_id)
  select p.id, pid from public.projects p where p.id = any(new.project_ids)
  on conflict do nothing;
  update public.invites set used_at = coalesce(used_at, now()), user_id = pid
   where email = new.email and (user_id is distinct from pid or used_at is null);
  return new;
end $$;

drop trigger if exists invites_apply_existing on public.invites;
create trigger invites_apply_existing
  after insert or update of department, name, is_game_part, is_admin, project_ids on public.invites
  for each row execute function public.apply_invite_to_existing();

-- ---------------------------------------------------------------------
-- 역할 종류 (단계에서 부서마다 맡는 역할: 주관, 의결, 검토, 협의 …)
-- ---------------------------------------------------------------------
create table if not exists public.role_types (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique,
  description text,
  sort_order  int  not null default 0,
  created_at  timestamptz not null default now()
);

alter table public.role_types enable row level security;
drop policy if exists "role_types read"  on public.role_types;
drop policy if exists "role_types write" on public.role_types;
create policy "role_types read"  on public.role_types for select using (public.is_approved());
create policy "role_types write" on public.role_types for all
  using (public.is_admin()) with check (public.is_admin());

insert into public.role_types (name, description, sort_order) values
  ('주관',     '실제로 업무를 수행하고 결과를 책임짐', 0),
  ('의결',     '최종 결정·승인',                       1),
  ('검토',     '결과물을 확인하고 의견·수정 요청',     2),
  ('협의',     '함께 논의해 방향을 정함',              3),
  ('의견 청취', '의견을 듣고, 반영 여부는 주관 부서가 판단', 4),
  ('공유',     '진행 상황만 공유받음',                  5)
on conflict (name) do nothing;

-- 역할 이름 변경 / 합치기: 모든 단계·템플릿에 반영
create or replace function public.rename_role_type(old_name text, new_name text)
returns void language plpgsql security definer set search_path = public as $$
declare
  n text := btrim(coalesce(new_name, ''));
begin
  if not public.is_admin() then
    raise exception '관리자만 역할 이름을 바꿀 수 있습니다';
  end if;
  if n = '' then
    raise exception '새 역할 이름을 입력하세요';
  end if;
  if old_name = n then
    return;
  end if;

  perform set_config('npd.skip_log', 'on', true);

  if exists (select 1 from public.role_types where name = n) then
    delete from public.role_types where name = old_name;
  else
    update public.role_types set name = n where name = old_name;
  end if;

  update public.stages s
     set dept_roles = (
       select coalesce(jsonb_object_agg(k, case when v #>> '{}' = old_name then to_jsonb(n) else v end), '{}'::jsonb)
       from jsonb_each(s.dept_roles) as x(k, v))
   where exists (select 1 from jsonb_each_text(s.dept_roles) as y(k, v) where v = old_name);

  update public.templates t
     set stages = coalesce((
       select jsonb_agg(
                case when jsonb_typeof(e->'dept_roles') = 'object' then
                  jsonb_set(e, '{dept_roles}', (
                    select coalesce(jsonb_object_agg(k, case when v #>> '{}' = old_name then to_jsonb(n) else v end), '{}'::jsonb)
                    from jsonb_each(e->'dept_roles') as x(k, v)))
                else e end
                order by ord)
       from jsonb_array_elements(t.stages) with ordinality as x(e, ord)
     ), '[]'::jsonb)
   where t.stages::text like '%' || old_name || '%';

  perform set_config('npd.skip_log', 'off', true);
end $$;

-- ---------------------------------------------------------------------
-- 구글 캘린더 연동
-- ---------------------------------------------------------------------
-- 프로젝트의 캘린더 말머리 (예: {OG26, 오리지널게임})
alter table public.projects add column if not exists calendar_tags text[] not null default '{}';

-- 단계의 캘린더 연동 상태
alter table public.stages add column if not exists cal_linked  boolean not null default false; -- 캘린더 일정과 연결됨
alter table public.stages add column if not exists cal_follow  boolean not null default true;  -- 계획일을 캘린더가 정함
alter table public.stages add column if not exists cal_missing boolean not null default false; -- 연결된 일정이 캘린더에서 모두 사라짐

-- ---------------------------------------------------------------------
-- 개인별 캘린더 (iCal 비공개 주소) — 주소는 본인만 볼 수 있음
-- ---------------------------------------------------------------------
create table if not exists public.calendar_sources (
  id             uuid primary key default gen_random_uuid(),
  owner_id       uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  label          text,
  ics_url        text not null check (ics_url like 'https://calendar.google.com/calendar/ical/%'),
  enabled        boolean not null default true,
  last_synced_at timestamptz,
  last_error     text,
  event_count    int not null default 0,   -- 말머리가 붙은 일정 수
  created_at     timestamptz not null default now()
);

alter table public.calendar_sources enable row level security;
drop policy if exists "cal sources own"          on public.calendar_sources;
drop policy if exists "cal sources admin delete" on public.calendar_sources;
create policy "cal sources own" on public.calendar_sources for all
  using (owner_id = auth.uid() and public.is_approved())
  with check (owner_id = auth.uid() and public.is_approved());
create policy "cal sources admin delete" on public.calendar_sources for delete using (public.is_admin());

-- 연결 현황 (주소는 빼고) — 모든 승인 사용자가 볼 수 있음
create or replace function public.calendar_sources_overview()
returns table (id uuid, owner_id uuid, label text, enabled boolean, last_synced_at timestamptz, last_error text, event_count int, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select id, owner_id, label, enabled, last_synced_at, last_error, event_count, created_at
  from public.calendar_sources
  where public.is_approved()
  order by created_at
$$;

-- ---------------------------------------------------------------------
-- 말머리가 붙은 일정만 저장 (개인 일정은 저장하지 않음). 서버 동기화가 기록.
-- ---------------------------------------------------------------------
create table if not exists public.calendar_events (
  key           text primary key,          -- 구글 일정 UID + 반복 회차
  uid           text not null,
  source_ids    uuid[] not null default '{}',
  tag           text not null,             -- 말머리 원문
  tag_norm      text not null,             -- 비교용 (소문자, 공백 제거)
  project_id    uuid references public.projects on delete set null,
  stage_id      uuid references public.stages on delete set null,
  stage_name    text not null,
  detail        text,                      -- '단계명 - 세부' 의 세부
  title         text not null,
  start_date    date not null,
  end_date      date not null,
  start_at      timestamptz,               -- 시간 일정이면 시작 시각
  all_day       boolean not null default false,
  done          boolean not null default false,
  organizer     text,
  attendees     text[] not null default '{}',
  desc_owner    text,                      -- 설명란 '담당:'
  desc_related  text[] not null default '{}',
  desc_roles    jsonb not null default '{}'::jsonb,
  removed       boolean not null default false,
  last_seen_at  timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index if not exists calendar_events_project_idx on public.calendar_events(project_id, stage_name);
create index if not exists calendar_events_tag_idx on public.calendar_events(tag_norm);
create index if not exists calendar_events_stage_idx on public.calendar_events(stage_id);

alter table public.calendar_events enable row level security;
drop policy if exists "cal events read" on public.calendar_events;
create policy "cal events read" on public.calendar_events for select using (public.is_approved());

-- 무시할 말머리 (대기함에서 '무시')
create table if not exists public.calendar_ignored_tags (
  tag_norm   text primary key,
  tag        text not null,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
alter table public.calendar_ignored_tags enable row level security;
drop policy if exists "cal ignored read"  on public.calendar_ignored_tags;
drop policy if exists "cal ignored write" on public.calendar_ignored_tags;
create policy "cal ignored read"  on public.calendar_ignored_tags for select using (public.is_approved());
create policy "cal ignored write" on public.calendar_ignored_tags for all
  using (public.is_game_part()) with check (public.is_game_part());

-- 마지막 동기화 결과 (한 줄)
create table if not exists public.calendar_sync_state (
  id          int primary key default 1 check (id = 1),
  last_run_at timestamptz,
  last_result jsonb not null default '{}'::jsonb
);
insert into public.calendar_sync_state (id) values (1) on conflict do nothing;
alter table public.calendar_sync_state enable row level security;
drop policy if exists "cal state read" on public.calendar_sync_state;
create policy "cal state read" on public.calendar_sync_state for select using (public.is_approved());

-- 화면 자동 갱신
do $$
begin
  begin alter publication supabase_realtime add table public.calendar_events; exception when others then null; end;
end $$;

-- ---------------------------------------------------------------------
-- 8. 실시간 반영 (다른 사람이 수정하면 화면이 자동 갱신)
-- ---------------------------------------------------------------------
do $$
begin
  begin alter publication supabase_realtime add table public.stages;     exception when others then null; end;
  begin alter publication supabase_realtime add table public.stage_logs; exception when others then null; end;
  begin alter publication supabase_realtime add table public.projects;   exception when others then null; end;
end $$;

-- ---------------------------------------------------------------------
-- 9. 캘린더 Apps Script 연결 (업데이트 007과 같은 내용)
-- ---------------------------------------------------------------------
-- 연결 방식: ics(비공개 주소를 서버가 읽음) / script(각자 Apps Script가 일정을 보내줌)
alter table public.calendar_sources add column if not exists kind text not null default 'ics';
alter table public.calendar_sources add column if not exists token_hash text;
alter table public.calendar_sources alter column ics_url drop not null;

alter table public.calendar_sources drop constraint if exists calendar_sources_ics_url_check;
alter table public.calendar_sources drop constraint if exists calendar_sources_kind_chk;
alter table public.calendar_sources add constraint calendar_sources_kind_chk check (
  (kind = 'ics'    and ics_url is not null and ics_url like 'https://calendar.google.com/calendar/ical/%')
  or (kind = 'script' and ics_url is null)
);
create unique index if not exists calendar_sources_token_idx on public.calendar_sources(token_hash) where token_hash is not null;

-- 연결 현황 (주소·코드는 빼고)
drop function if exists public.calendar_sources_overview();
create function public.calendar_sources_overview()
returns table (id uuid, owner_id uuid, label text, kind text, enabled boolean, last_synced_at timestamptz, last_error text, event_count int, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select id, owner_id, label, kind, enabled, last_synced_at, last_error, event_count, created_at
  from public.calendar_sources
  where public.is_approved()
  order by created_at
$$;

-- Apps Script 연결 코드 만들기 (p_id를 주면 그 연결의 코드를 새로 발급 → 이전 코드는 더 이상 안 됨)
-- 코드는 이때 한 번만 돌려주고, DB에는 해시만 저장
create or replace function public.calendar_script_issue(p_label text default null, p_id uuid default null)
returns table (id uuid, token text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  t   text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  h   text := encode(sha256(convert_to(t, 'UTF8')), 'hex');
  sid uuid;
begin
  if auth.uid() is null or not public.is_approved() then
    raise exception '승인된 사용자만 사용할 수 있습니다';
  end if;
  if p_id is null then
    insert into public.calendar_sources (owner_id, label, kind, ics_url, token_hash)
    values (auth.uid(), nullif(trim(coalesce(p_label, '')), ''), 'script', null, h)
    returning calendar_sources.id into sid;
  else
    update public.calendar_sources s
       set token_hash = h, last_error = null, enabled = true
     where s.id = p_id and s.owner_id = auth.uid() and s.kind = 'script'
    returning s.id into sid;
    if sid is null then
      raise exception '캘린더 연결을 찾을 수 없습니다';
    end if;
  end if;
  return query select sid, t;
end $$;

-- ---------------------------------------------------------------------
-- 10. 그룹·라벨·체크리스트·링크·선후 관계·참조 코드·서식 기록 (업데이트 008과 같은 내용)
-- ---------------------------------------------------------------------
-- ---------------------------------------------------------------------
-- 1. 그룹: 단계를 묶는 상위 분류. 그룹 안에 그룹을 계속 넣을 수 있음
--    같은 부모 안에서는 그룹과 단계가 sort_order 하나로 섞여서 정렬됨
-- ---------------------------------------------------------------------
create table if not exists public.stage_groups (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects on delete cascade,
  parent_id  uuid references public.stage_groups on delete set null,
  name       text not null,
  sort_order int  not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists stage_groups_project_idx on public.stage_groups(project_id, parent_id, sort_order);
alter table public.stages add column if not exists group_id uuid references public.stage_groups on delete set null;

alter table public.stage_groups enable row level security;
drop policy if exists "groups read"  on public.stage_groups;
drop policy if exists "groups write" on public.stage_groups;
create policy "groups read"  on public.stage_groups for select using (public.is_approved());
create policy "groups write" on public.stage_groups for all
  using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));

-- ---------------------------------------------------------------------
-- 2. 업무 속성 라벨 (전체 공용 목록, 게임파트가 관리). 단계마다 여러 개
-- ---------------------------------------------------------------------
create table if not exists public.stage_labels (
  id         uuid primary key default gen_random_uuid(),
  name       text not null unique,
  color      text,
  sort_order int  not null default 0,
  created_at timestamptz not null default now()
);
alter table public.stages add column if not exists label_ids uuid[] not null default '{}';
create index if not exists stages_labels_idx on public.stages using gin(label_ids);

alter table public.stage_labels enable row level security;
drop policy if exists "labels read"  on public.stage_labels;
drop policy if exists "labels write" on public.stage_labels;
create policy "labels read"  on public.stage_labels for select using (public.is_approved());
create policy "labels write" on public.stage_labels for all
  using (public.is_game_part()) with check (public.is_game_part());

-- 라벨을 지우면 단계에서도 빼기 (변경 기록은 남기지 않음)
create or replace function public.stage_label_deleted()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform set_config('npd.skip_log', 'on', true);
  update public.stages set label_ids = array_remove(label_ids, old.id) where old.id = any(label_ids);
  perform set_config('npd.skip_log', '', true);
  return old;
end $$;
drop trigger if exists stage_labels_cleanup on public.stage_labels;
create trigger stage_labels_cleanup after delete on public.stage_labels
  for each row execute function public.stage_label_deleted();

insert into public.stage_labels (name, color, sort_order)
select v.name, v.color, v.ord from (values
  ('기획', '#6366f1', 1), ('디자인', '#ec4899', 2), ('개발', '#0ea5e9', 3),
  ('생산', '#f59e0b', 4), ('계약·법무', '#64748b', 5), ('마케팅', '#10b981', 6)
) as v(name, color, ord)
where not exists (select 1 from public.stage_labels);

-- ---------------------------------------------------------------------
-- 3. 단계별 체크리스트
-- ---------------------------------------------------------------------
create table if not exists public.stage_checks (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects on delete cascade,
  stage_id   uuid not null references public.stages on delete cascade,
  body       text not null,
  done       boolean not null default false,
  sort_order int  not null default 0,
  done_by    uuid references public.profiles(id) on delete set null,
  done_at    timestamptz,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists stage_checks_stage_idx on public.stage_checks(stage_id, sort_order);
create index if not exists stage_checks_project_idx on public.stage_checks(project_id);

alter table public.stage_checks enable row level security;
drop policy if exists "checks read"  on public.stage_checks;
drop policy if exists "checks write" on public.stage_checks;
create policy "checks read"  on public.stage_checks for select using (public.is_approved());
create policy "checks write" on public.stage_checks for all
  using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));

-- ---------------------------------------------------------------------
-- 4. 파일·링크 (구글 드라이브 등)
-- ---------------------------------------------------------------------
create table if not exists public.stage_links (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects on delete cascade,
  stage_id   uuid not null references public.stages on delete cascade,
  title      text,
  url        text not null check (url ~* '^https?://'),
  sort_order int  not null default 0,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists stage_links_stage_idx on public.stage_links(stage_id, sort_order);
create index if not exists stage_links_project_idx on public.stage_links(project_id);

alter table public.stage_links enable row level security;
drop policy if exists "links read"  on public.stage_links;
drop policy if exists "links write" on public.stage_links;
create policy "links read"  on public.stage_links for select using (public.is_approved());
create policy "links write" on public.stage_links for all
  using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));

-- ---------------------------------------------------------------------
-- 5. 선후 관계: pred(앞 단계)가 끝나야 succ(뒤 단계)가 시작
-- ---------------------------------------------------------------------
create table if not exists public.stage_deps (
  project_id uuid not null references public.projects on delete cascade,
  pred_id    uuid not null references public.stages on delete cascade,
  succ_id    uuid not null references public.stages on delete cascade,
  created_at timestamptz not null default now(),
  primary key (pred_id, succ_id),
  check (pred_id <> succ_id)
);
create index if not exists stage_deps_project_idx on public.stage_deps(project_id);
create index if not exists stage_deps_succ_idx on public.stage_deps(succ_id);

alter table public.stage_deps enable row level security;
drop policy if exists "deps read"  on public.stage_deps;
drop policy if exists "deps write" on public.stage_deps;
create policy "deps read"  on public.stage_deps for select using (public.is_approved());
create policy "deps write" on public.stage_deps for all
  using (public.can_edit_project(project_id)) with check (public.can_edit_project(project_id));

-- ---------------------------------------------------------------------
-- 6. 단계 참조 코드 (예: NPD-K7Q2M) — 지라·컨플루언스에 적어두면 NPD가 찾아옴
-- ---------------------------------------------------------------------
create or replace function public.gen_ref_code()
returns text language plpgsql volatile set search_path = public as $$
declare
  abc  constant text := '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
  code text;
begin
  loop
    code := 'NPD-';
    for i in 1..5 loop
      code := code || substr(abc, 1 + floor(random() * length(abc))::int, 1);
    end loop;
    exit when not exists (select 1 from public.stages where ref_code = code);
  end loop;
  return code;
end $$;

alter table public.stages add column if not exists ref_code text;
alter table public.stages alter column ref_code set default public.gen_ref_code();
do $$
begin
  perform set_config('npd.skip_log', 'on', true);
  update public.stages set ref_code = public.gen_ref_code() where ref_code is null;
  perform set_config('npd.skip_log', '', true);
end $$;
create unique index if not exists stages_ref_code_idx on public.stages(ref_code);

-- ---------------------------------------------------------------------
-- 7. 진행 기록: 서식(HTML), 수정, 외부 출처(지라·컨플루언스)
-- ---------------------------------------------------------------------
alter table public.stage_logs add column if not exists body_html text;      -- 서식 있는 본문 (body는 검색·내보내기용 글자)
alter table public.stage_logs add column if not exists edited_at timestamptz;
alter table public.stage_logs add column if not exists source text;         -- null: 직접 작성 / jira / confluence
alter table public.stage_logs add column if not exists ext_key text;        -- 예: jira:GAME-12, confluence:123456
alter table public.stage_logs add column if not exists ext_url text;
alter table public.stage_logs add column if not exists ext_title text;
alter table public.stage_logs add column if not exists ext_status text;
create unique index if not exists stage_logs_ext_idx on public.stage_logs(stage_id, ext_key) where ext_key is not null;

-- 작성자는 자기 기록 수정, 편집 권한자는 기록 안 체크박스 체크 가능 ('변경' 기록은 그대로)
drop policy if exists "logs update" on public.stage_logs;
create policy "logs update" on public.stage_logs for update
  using (kind <> 'change' and source is null and (author_id = auth.uid() or public.can_edit_project(project_id)))
  with check (kind <> 'change' and source is null);

-- 단계 설명(주요내용)도 서식 지원
alter table public.stages add column if not exists description_html text;

-- ---------------------------------------------------------------------
-- 8. 외부 연동 상태 (컨플루언스 마지막 수집 시각 등)
-- ---------------------------------------------------------------------
create table if not exists public.integration_state (
  key        text primary key,
  value      jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.integration_state enable row level security;
drop policy if exists "integration read" on public.integration_state;
create policy "integration read" on public.integration_state for select using (public.is_approved());

-- 화면 자동 갱신
do $$
begin
  begin alter publication supabase_realtime add table public.stage_groups; exception when others then null; end;
  begin alter publication supabase_realtime add table public.stage_checks; exception when others then null; end;
  begin alter publication supabase_realtime add table public.stage_links;  exception when others then null; end;
  begin alter publication supabase_realtime add table public.stage_deps;   exception when others then null; end;
end $$;

-- ---------------------------------------------------------------------
-- 11. 단계 아래 하위 단계 (업데이트 009와 같은 내용)
-- ---------------------------------------------------------------------
-- 상위 단계 (상위 단계를 지우면 화면에서 하위 단계를 한 칸 위로 옮긴 뒤 지움)
alter table public.stages add column if not exists parent_id uuid references public.stages on delete set null;
create index if not exists stages_parent_idx on public.stages(parent_id);

-- 자기 자신이나 자기 아래 단계를 상위로 지정하지 못하게
create or replace function public.check_stage_parent()
returns trigger language plpgsql set search_path = public as $$
declare
  p uuid := new.parent_id;
  guard int := 0;
begin
  if p is null then return new; end if;
  if p = new.id then raise exception '자기 자신 아래로는 넣을 수 없습니다'; end if;
  while p is not null and guard < 200 loop
    if p = new.id then raise exception '자기 하위 단계 아래로는 넣을 수 없습니다'; end if;
    select parent_id into p from public.stages where id = p;
    guard := guard + 1;
  end loop;
  return new;
end $$;
drop trigger if exists stages_check_parent on public.stages;
create trigger stages_check_parent before insert or update of parent_id on public.stages
  for each row execute function public.check_stage_parent();

-- ---------------------------------------------------------------------
-- 12. 지라·컨플루언스 변경 감지 (업데이트 010과 같은 내용)
-- ---------------------------------------------------------------------
alter table public.stage_logs add column if not exists ext_hash text;

-- ---------------------------------------------------------------------
-- 13. 크롬 확장 프로그램 연결 코드 (업데이트 011과 같은 내용)
-- ---------------------------------------------------------------------
create table if not exists public.ext_tokens (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  label        text,
  token_hash   text not null unique,     -- 코드는 저장하지 않고 해시만
  created_at   timestamptz not null default now(),
  last_used_at timestamptz
);
alter table public.ext_tokens enable row level security;
drop policy if exists "ext tokens own" on public.ext_tokens;
create policy "ext tokens own" on public.ext_tokens for select using (owner_id = auth.uid());
drop policy if exists "ext tokens delete own" on public.ext_tokens;
create policy "ext tokens delete own" on public.ext_tokens for delete using (owner_id = auth.uid());

-- 연결 코드 발급 (코드는 이때 한 번만 돌려줌)
create or replace function public.ext_token_issue(p_label text default null)
returns table (id uuid, token text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  t   text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  sid uuid;
begin
  if auth.uid() is null or not public.is_approved() then
    raise exception '승인된 사용자만 사용할 수 있습니다';
  end if;
  insert into public.ext_tokens (owner_id, label, token_hash)
  values (auth.uid(), nullif(trim(coalesce(p_label, '')), ''), encode(sha256(convert_to(t, 'UTF8')), 'hex'))
  returning ext_tokens.id into sid;
  return query select sid, t;
end $$;

-- ---------------------------------------------------------------------
-- 14. 지라·컨플루언스 기록 연결 해제·지우기 (업데이트 012와 같은 내용)
-- ---------------------------------------------------------------------
alter table public.stage_logs add column if not exists ext_detached_at timestamptz; -- 원문에서 단계 코드가 빠진 때 (기록은 남김)
alter table public.stage_logs add column if not exists ext_deleted_at timestamptz;  -- NPD에서 지운 때 (다시 수집하지 않음)

-- 수집된 기록 지우기: 그 프로젝트 편집 권한이 있으면
create or replace function public.ext_log_hide(p_ids uuid[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.stage_logs
     set ext_deleted_at = now()
   where id = any(p_ids)
     and source is not null
     and ext_deleted_at is null
     and public.can_edit_project(project_id);
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- 15. 지운 지라·컨플루언스 기록 되살리기 (업데이트 013과 같은 내용)
-- ---------------------------------------------------------------------
create or replace function public.ext_log_restore(p_ids uuid[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.stage_logs
     set ext_deleted_at = null
   where id = any(p_ids)
     and source is not null
     and ext_deleted_at is not null
     and public.can_edit_project(project_id);
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- 16. 메모 (회의록·아이디어·자유 메모, 문서/마인드맵) (업데이트 014와 같은 내용)
-- ---------------------------------------------------------------------
create table if not exists public.notes (
  id          uuid primary key default gen_random_uuid(),
  title       text not null default '',
  kind        text not null default 'doc' check (kind in ('doc', 'mindmap')),
  category    text not null default 'memo' check (category in ('memo', 'meeting', 'idea')),
  note_date   date not null default ((now() at time zone 'Asia/Seoul')::date),
  body_html   text,
  body_text   text,
  mindmap     jsonb,
  project_id  uuid references public.projects(id) on delete set null,
  stage_ids   uuid[] not null default '{}',
  visibility  text not null default 'shared' check (visibility in ('shared', 'private')),
  author_id   uuid references public.profiles(id) on delete set null default auth.uid(),
  updated_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create index if not exists notes_updated_idx on public.notes (updated_at desc);
create index if not exists notes_project_idx on public.notes (project_id);
create index if not exists notes_stage_ids_idx on public.notes using gin (stage_ids);

-- 고친 사람·시간 자동, 작성자·공개 범위는 작성자만 바꿀 수 있음
create or replace function public.notes_touch()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.author_id := coalesce(auth.uid(), new.author_id);
    new.updated_by := new.author_id;
    new.created_at := now();
    new.updated_at := now();
    return new;
  end if;
  if auth.uid() is not null and old.author_id is distinct from auth.uid() then
    new.author_id := old.author_id;
    new.visibility := old.visibility;
  end if;
  new.created_at := old.created_at;
  new.updated_by := coalesce(auth.uid(), new.updated_by);
  new.updated_at := clock_timestamp();
  return new;
end $$;

drop trigger if exists notes_touch on public.notes;
create trigger notes_touch before insert or update on public.notes
  for each row execute function public.notes_touch();

alter table public.notes enable row level security;

drop policy if exists notes_select on public.notes;
create policy notes_select on public.notes for select
  using (public.is_approved() and (visibility = 'shared' or author_id = auth.uid()));

drop policy if exists notes_insert on public.notes;
create policy notes_insert on public.notes for insert
  with check (public.is_approved());

drop policy if exists notes_update on public.notes;
create policy notes_update on public.notes for update
  using (author_id = auth.uid() or (visibility = 'shared' and public.is_game_part()))
  with check (author_id = auth.uid() or (visibility = 'shared' and public.is_game_part()));

drop policy if exists notes_delete on public.notes;
create policy notes_delete on public.notes for delete
  using (author_id = auth.uid() or public.is_admin());

do $$ begin
  begin alter publication supabase_realtime add table public.notes; exception when others then null; end;
end $$;

-- ---------------------------------------------------------------------
-- 17. 메모 폴더 (업데이트 015와 같은 내용)
-- ---------------------------------------------------------------------
create table if not exists public.note_folders (
  id          uuid primary key default gen_random_uuid(),
  name        text not null default '새 폴더',
  parent_id   uuid references public.note_folders(id) on delete set null,
  sort_order  double precision not null default 0,
  visibility  text not null default 'shared' check (visibility in ('shared', 'private')),
  owner_id    uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists note_folders_parent_idx on public.note_folders (parent_id);

alter table public.notes add column if not exists folder_id uuid references public.note_folders(id) on delete set null;
create index if not exists notes_folder_idx on public.notes (folder_id);

-- 주인·공개 범위 보호, 자기 안으로 옮기기 막기
create or replace function public.note_folders_touch()
returns trigger language plpgsql security definer set search_path = public as $$
declare cur uuid; depth int := 0;
begin
  if tg_op = 'INSERT' then
    new.owner_id := coalesce(auth.uid(), new.owner_id);
    new.created_at := now();
  else
    if auth.uid() is not null and old.owner_id is distinct from auth.uid() then
      new.owner_id := old.owner_id;
      new.visibility := old.visibility;
    end if;
    new.created_at := old.created_at;
  end if;
  new.updated_at := now();
  new.name := coalesce(nullif(btrim(new.name), ''), '새 폴더');
  cur := new.parent_id;
  while cur is not null loop
    if cur = new.id then
      raise exception '폴더를 자기 안(하위 폴더)으로 옮길 수 없습니다';
    end if;
    depth := depth + 1;
    exit when depth > 200;
    select parent_id into cur from public.note_folders where id = cur;
  end loop;
  return new;
end $$;

drop trigger if exists note_folders_touch on public.note_folders;
create trigger note_folders_touch before insert or update on public.note_folders
  for each row execute function public.note_folders_touch();

alter table public.note_folders enable row level security;

drop policy if exists note_folders_select on public.note_folders;
create policy note_folders_select on public.note_folders for select
  using (public.is_approved() and (visibility = 'shared' or owner_id = auth.uid()));

drop policy if exists note_folders_insert on public.note_folders;
create policy note_folders_insert on public.note_folders for insert
  with check (public.is_approved());

drop policy if exists note_folders_update on public.note_folders;
create policy note_folders_update on public.note_folders for update
  using (owner_id = auth.uid() or (visibility = 'shared' and public.is_game_part()))
  with check (owner_id = auth.uid() or (visibility = 'shared' and public.is_game_part()));

-- 직접 지우기는 막고, 아래 함수로만 (안의 내용을 한 칸 위로 옮긴 뒤 지움)
drop policy if exists note_folders_delete on public.note_folders;

create or replace function public.note_folder_delete(p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare f public.note_folders;
begin
  select * into f from public.note_folders where id = p_id;
  if not found then return false; end if;
  if not (f.owner_id = auth.uid()
          or (f.visibility = 'shared' and public.is_game_part())
          or public.is_admin()) then
    raise exception '이 폴더를 지울 권한이 없습니다';
  end if;
  update public.notes set folder_id = f.parent_id where folder_id = p_id;
  update public.note_folders set parent_id = f.parent_id where parent_id = p_id;
  delete from public.note_folders where id = p_id;
  return true;
end $$;

do $$ begin
  begin alter publication supabase_realtime add table public.note_folders; exception when others then null; end;
end $$;

-- ---------------------------------------------------------------------
-- 18. 메모 노션식 기능 (업데이트 016과 같은 내용)
-- ---------------------------------------------------------------------
alter table public.notes add column if not exists icon text;
alter table public.notes add column if not exists cover text;
alter table public.notes add column if not exists deleted_at timestamptz;
alter table public.notes add column if not exists is_template boolean not null default false;
alter table public.notes add column if not exists mention_ids uuid[] not null default '{}';
alter table public.notes add column if not exists ref_note_ids uuid[] not null default '{}';
alter table public.notes add column if not exists ref_stage_ids uuid[] not null default '{}';

create index if not exists notes_mention_idx on public.notes using gin (mention_ids);
create index if not exists notes_ref_note_idx on public.notes using gin (ref_note_ids);
create index if not exists notes_ref_stage_idx on public.notes using gin (ref_stage_ids);
create index if not exists notes_deleted_idx on public.notes (deleted_at);

-- ---- 즐겨찾기 (사람마다) ---------------------------------------------------
create table if not exists public.note_favorites (
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  note_id    uuid not null references public.notes(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, note_id)
);
alter table public.note_favorites enable row level security;
drop policy if exists note_favorites_own on public.note_favorites;
create policy note_favorites_own on public.note_favorites for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.is_approved());

-- ---- 버전 기록 ------------------------------------------------------------
create table if not exists public.note_versions (
  id         uuid primary key default gen_random_uuid(),
  note_id    uuid not null references public.notes(id) on delete cascade,
  title      text,
  kind       text,
  body_html  text,
  mindmap    jsonb,
  created_at timestamptz not null default now(),
  created_by uuid references public.profiles(id) on delete set null
);
create index if not exists note_versions_note_idx on public.note_versions (note_id, created_at desc);
alter table public.note_versions enable row level security;

-- 메모를 볼 수 있으면 버전도 볼 수 있음 (메모의 권한 규칙이 그대로 적용됨)
drop policy if exists note_versions_select on public.note_versions;
create policy note_versions_select on public.note_versions for select
  using (exists (select 1 from public.notes n where n.id = note_id));

-- 되돌리기 직전 상태를 남길 때: 그 메모를 고칠 수 있는 사람만
drop policy if exists note_versions_insert on public.note_versions;
create policy note_versions_insert on public.note_versions for insert
  with check (exists (
    select 1 from public.notes n
    where n.id = note_id
      and (n.author_id = auth.uid() or (n.visibility = 'shared' and public.is_game_part()))
  ));

-- 고치기 시작할 때(10분 넘게 쉬었다가) 직전 내용을 자동으로 남김, 메모당 50개까지
create or replace function public.notes_snapshot()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (old.body_html is distinct from new.body_html
      or old.mindmap is distinct from new.mindmap
      or old.title is distinct from new.title)
     and (old.body_html is not null or old.mindmap is not null)
     and not exists (
       select 1 from public.note_versions v
       where v.note_id = old.id and v.created_at > now() - interval '10 minutes'
     ) then
    insert into public.note_versions (note_id, title, kind, body_html, mindmap, created_by)
    values (old.id, old.title, old.kind, old.body_html, old.mindmap, coalesce(old.updated_by, old.author_id));
    delete from public.note_versions
    where note_id = old.id
      and id not in (select id from public.note_versions where note_id = old.id order by created_at desc limit 50);
  end if;
  return new;
end $$;

drop trigger if exists notes_snapshot on public.notes;
create trigger notes_snapshot before update on public.notes
  for each row execute function public.notes_snapshot();

-- ---- 휴지통: 30일 지난 메모는 완전히 지움 (휴지통을 열 때 부름) -----------
create or replace function public.note_trash_purge()
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not public.is_approved() then return 0; end if;
  delete from public.notes where deleted_at is not null and deleted_at < now() - interval '30 days';
  get diagnostics n = row_count;
  return n;
end $$;

-- ---- 이미지·파일 저장 공간 -------------------------------------------------
do $$
begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    insert into storage.buckets (id, name, public, file_size_limit)
    values ('npd-files', 'npd-files', false, 20971520)
    on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

    execute 'drop policy if exists npd_files_read on storage.objects';
    execute $p$create policy npd_files_read on storage.objects for select to authenticated
             using (bucket_id = 'npd-files' and public.is_approved())$p$;
    execute 'drop policy if exists npd_files_insert on storage.objects';
    execute $p$create policy npd_files_insert on storage.objects for insert to authenticated
             with check (bucket_id = 'npd-files' and public.is_approved())$p$;
  end if;
end $$;

do $$ begin
  begin alter publication supabase_realtime add table public.note_favorites; exception when others then null; end;
end $$;

-- ============================================================
-- 19. 대시보드 프로젝트 순서 (업데이트 017과 같은 내용)
-- ============================================================

alter table public.projects add column if not exists sort_order integer;

-- 처음 한 번: 지금까지 보이던 순서(최근 만든 것 먼저)로 번호 매기기
update public.projects p
   set sort_order = s.rn
  from (select id, row_number() over (order by created_at desc) as rn from public.projects) s
 where p.id = s.id and p.sort_order is null;

-- 순서 한 번에 저장 (게임파트만). 넘긴 순서대로 1, 2, 3 …
create or replace function public.project_reorder(ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_game_part() then
    raise exception '프로젝트 순서는 게임파트만 바꿀 수 있습니다';
  end if;
  update public.projects p
     set sort_order = x.ord
    from unnest(ids) with ordinality as x(id, ord)
   where p.id = x.id
     and p.sort_order is distinct from x.ord;
end $$;

revoke all on function public.project_reorder(uuid[]) from public;
grant execute on function public.project_reorder(uuid[]) to authenticated;
