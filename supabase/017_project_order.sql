-- 017: 대시보드 프로젝트 순서 (끌어서 바꾸기)
--   Supabase SQL Editor 에 붙여넣고 Run (여러 번 실행해도 안전)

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
