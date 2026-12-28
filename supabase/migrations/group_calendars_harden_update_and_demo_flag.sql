-- =========================================================
-- group_calendars 권한 강화 + 데모방 플래그
--
-- 문제 1) group_calendars_update_allow_self_leave.sql 이
--         `with check (true)` 로 바뀌면서, 멤버이기만 하면
--         members 배열(다른 멤버 전원 제거), created_by, name 을
--         마음대로 바꿀 수 있었다. 나가기는 이미
--         leave_group_calendar RPC(SECURITY DEFINER)로 처리하므로
--         UPDATE 정책을 열어 둘 이유가 없다.
-- 문제 2) auto_join_synthetic_group.sql 의 트리거가 방을 "이름"으로
--         찾아서, 누구나 같은 이름의 방을 만들면 이후 신규 가입자가
--         그 방에 자동으로 들어갔다.
--
-- 해결:
--   1) UPDATE 정책의 WITH CHECK 를 "수정 후에도 내가 멤버" 로 되돌림
--   2) BEFORE UPDATE 트리거로 앱이 의도한 규칙만 허용
--        - created_by, is_demo 는 클라이언트가 바꿀 수 없음
--        - 생성자가 아니면 멤버를 "추가"만 할 수 있음(제거 불가)
--        - service_role(auth.uid() 가 null)은 예외(시드 스크립트용)
--   3) is_demo 컬럼을 추가하고, 자동 가입 트리거는 is_demo 로만 방을 찾음
--   4) 클라이언트는 is_demo = true 인 방을 만들 수 없음
--
-- 멱등: 여러 번 실행해도 안전.
-- 주의: 파일명에 타임스탬프가 없어 이름순 실행 순서가 보장되지 않는다.
--       이 파일은 shared_calendar_initial_schema.sql,
--       group_calendars_update_allow_self_leave.sql,
--       auto_join_synthetic_group.sql 다음에 실행해야 한다.
-- =========================================================

-- 1) is_demo 플래그 ---------------------------------------------
alter table public.group_calendars
  add column if not exists is_demo boolean not null default false;

-- 기존 데모방 표시: 합성 페르소나(@sc-eval.local)가 만든 방만 데모방으로 인정
update public.group_calendars g
set    is_demo = true
from   auth.users u
where  g.created_by = u.id
  and  u.email like '%@sc-eval.local'
  and  g.name = 'OO동아리 (예시)';

-- 2) INSERT 정책: 클라이언트는 데모방을 만들 수 없음 ---------------
drop policy if exists "group_calendars_insert_self" on public.group_calendars;
create policy "group_calendars_insert_self" on public.group_calendars
  for insert
  with check (auth.uid() = created_by and is_demo = false);

-- 3) UPDATE 정책: 수정 전·후 모두 내가 멤버여야 함 --------------------
drop policy if exists "group_calendars_update_member" on public.group_calendars;
create policy "group_calendars_update_member" on public.group_calendars
  for update
  using (auth.uid() = any(members))
  with check (auth.uid() = any(members));

-- 4) UPDATE 규칙 트리거 ---------------------------------------------
create or replace function public.enforce_group_calendar_update_rules()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  -- service_role / SECURITY DEFINER 함수(leave_group_calendar 등)는 통과
  if auth.uid() is null or current_user <> 'authenticated' then
    return new;
  end if;

  if new.created_by is distinct from old.created_by then
    raise exception '달력방 생성자는 바꿀 수 없습니다';
  end if;

  if new.is_demo is distinct from old.is_demo then
    raise exception '데모방 설정은 바꿀 수 없습니다';
  end if;

  -- 생성자가 아니면 기존 멤버를 뺄 수 없음(추가만 가능)
  if auth.uid() <> old.created_by and not (new.members @> old.members) then
    raise exception '다른 멤버를 내보낼 권한이 없습니다';
  end if;

  return new;
end;
$$;

drop trigger if exists group_calendars_enforce_update_rules on public.group_calendars;
create trigger group_calendars_enforce_update_rules
  before update on public.group_calendars
  for each row
  execute function public.enforce_group_calendar_update_rules();

-- 5) 자동 가입 트리거: 이름 대신 is_demo 로 찾기 -----------------------
create or replace function public.add_new_user_to_synthetic_group()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.group_calendars
  set    members    = array_append(members, new.id),
         updated_at = now()
  where  is_demo = true
    and  not (new.id = any(members));   -- 중복 방지(멱등)
  return new;
end;
$$;
