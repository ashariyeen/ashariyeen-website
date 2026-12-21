-- =====================================================================
-- منظمة الأشعريين لكفالة الأيتام — قاعدة البيانات (Supabase / PostgreSQL)
-- الصق هذا الملف كاملاً في: SQL Editor ← New query ← Run
-- يمكن تشغيله أكثر من مرة دون أن يكرر شيئاً.
-- =====================================================================

-- ---------- 1) الحسابات والأدوار ----------
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  role        text not null default 'donor' check (role in ('donor','family','admin')),
  full_name   text,
  phone       text,
  created_at  timestamptz not null default now()
);

-- ينشئ ملفاً لكل مستخدم جديد تلقائياً (دوره متبرع افتراضياً)
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, phone, full_name)
  values (new.id, new.phone, new.raw_user_meta_data->>'full_name')
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- هل المستخدم الحالي من إدارة المنظمة؟
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

-- دور المستخدم الحالي (تُستعمل داخل قواعد الحماية دون تكرار ذاتي)
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid();
$$;

-- ---------- 2) الحالات العاجلة والمشاريع (ما يُعرض على الموقع) ----------
create table if not exists public.campaigns (
  id          text primary key,                 -- مثل: ramadan, kafala, c027
  kind        text not null check (kind in ('urgent','project','pharmacy','waqf','general','deduct')),
  code        text,                             -- رقم الحالة للعرض، مثل: حالة ٠٢٧
  title       text not null,
  description text,
  chip        text,                             -- شارة: موسم قريب، دائم...
  unit        text,                             -- السلة، كسوة يتيم...
  unit_price  numeric(14,2),
  goal        numeric(14,2),
  raised_offline numeric(14,2) not null default 0, -- مبالغ جُمعت خارج الموقع
  active      boolean not null default true,
  sort        int not null default 0,
  created_at  timestamptz not null default now()
);

-- أرقام عامة تظهر في الواجهة (عدد الأيتام، الأسر، الوصفات...)
create table if not exists public.site_stats (
  key   text primary key,
  value numeric not null,
  label text
);

-- ---------- 3) التبرعات ----------
create table if not exists public.donations (
  id          uuid primary key default gen_random_uuid(),
  ref         text unique default upper(substr(md5(random()::text), 1, 8)), -- رقم مرجعي للمتبرع
  donor_id    uuid references public.profiles(id) on delete set null,
  campaign_id text not null references public.campaigns(id),
  amount      numeric(14,2) not null check (amount > 0),
  method      text not null check (method in ('bank','office','deduct')),
  donor_name  text,
  phone       text not null,
  status      text not null default 'pledged'
              check (status in ('pledged','confirmed','spent','cancelled')),
  created_at  timestamptz not null default now()
);
alter table public.donations add column if not exists email text;
create index if not exists donations_email_idx on public.donations(lower(email));
create index if not exists donations_phone_idx on public.donations(phone);
create index if not exists donations_donor_idx on public.donations(donor_id);

-- أين صُرف كل تبرع (تُدخلها الإدارة)
create table if not exists public.donation_uses (
  id          uuid primary key default gen_random_uuid(),
  donation_id uuid not null references public.donations(id) on delete cascade,
  amount      numeric(14,2) not null check (amount > 0),
  note        text not null,                    -- مثال: صُرفت كفالة ديسمبر لأسرتين في الدامر
  spent_on    date not null default current_date,
  created_at  timestamptz not null default now()
);

-- مجموع ما جُمع لكل حالة/مشروع (يعرض الأرقام فقط، لا أسماء ولا هواتف)
create or replace function public.campaign_totals()
returns table (campaign_id text, raised numeric)
language sql stable security definer set search_path = public as $$
  select c.id,
         c.raised_offline + coalesce(sum(d.amount) filter (where d.status in ('confirmed','spent')), 0)
  from public.campaigns c
  left join public.donations d on d.campaign_id = c.id
  where c.active
  group by c.id, c.raised_offline;
$$;

-- تسجيل تعهد تبرع من نافذة التبرع، ويعيد الرقم المرجعي للمتبرع
drop function if exists public.create_pledge(text, numeric, text, text, text);
create or replace function public.create_pledge(
  p_campaign text, p_amount numeric, p_method text, p_name text, p_phone text, p_email text default null)
returns text
language plpgsql security definer set search_path = public as $$
declare r text;
begin
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 then raise exception 'مبلغ غير صالح'; end if;
  if coalesce(length(regexp_replace(p_phone, '\D', '', 'g')), 0) < 9 then raise exception 'رقم هاتف غير صالح'; end if;
  insert into public.donations (donor_id, campaign_id, amount, method, donor_name, phone, email)
  values (auth.uid(), p_campaign, p_amount, p_method, nullif(trim(p_name), ''), trim(p_phone), nullif(lower(trim(p_email)), ''))
  returning ref into r;
  return r;
end $$;

-- يربط التبرعات السابقة بحساب المتبرع إذا تطابق البريد أو الهاتف الذي أثبته عند الدخول
create or replace function public.claim_my_donations() returns int
language plpgsql security definer set search_path = public as $$
declare p text; m text; n int;
begin
  select phone, lower(email) into p, m from auth.users where id = auth.uid();
  if p is null and m is null then return 0; end if;
  update public.donations set donor_id = auth.uid()
   where donor_id is null
     and ((m is not null and lower(email) = m)
       or (p is not null and regexp_replace(phone, '\D', '', 'g') = regexp_replace(p, '\D', '', 'g')));
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------- 4) الأسر والأيتام ----------
-- طلبات التسجيل المبدئي من نموذج الموقع
create table if not exists public.registration_requests (
  id            uuid primary key default gen_random_uuid(),
  guardian_name text not null,
  phone         text not null,
  area          text not null,
  orphan_count  int  not null check (orphan_count between 1 and 15),
  need          text,
  notes         text,
  status        text not null default 'new' check (status in ('new','visited','accepted','rejected')),
  created_at    timestamptz not null default now()
);

-- الأسر المعتمدة (تُضاف من الإدارة بعد زيارة الباحث)
create table if not exists public.families (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid unique references public.profiles(id) on delete set null,
  file_no         text unique not null,         -- رقم ملف الأسرة
  guardian_name   text not null,
  phone           text not null,
  area            text,
  orphans_count   int not null default 1,
  monthly_amount  numeric(14,2) not null default 0,
  status          text not null default 'active' check (status in ('active','paused','closed')),
  created_at      timestamptz not null default now()
);

-- ما استلمته الأسرة والمواعيد القادمة
create table if not exists public.family_events (
  id         uuid primary key default gen_random_uuid(),
  family_id  uuid not null references public.families(id) on delete cascade,
  kind       text not null check (kind in ('payment','distribution','appointment','pharmacy')),
  title      text not null,                     -- مثال: كفالة يناير، توزيع سلة رمضان
  amount     numeric(14,2),
  event_date date not null,
  done       boolean not null default false,
  created_at timestamptz not null default now()
);

-- طلبات المساعدة العلاجية من بوابة الأسرة
create table if not exists public.aid_requests (
  id         uuid primary key default gen_random_uuid(),
  family_id  uuid not null references public.families(id) on delete cascade,
  kind       text not null default 'medical',
  details    text not null,
  status     text not null default 'new' check (status in ('new','reviewing','approved','rejected')),
  created_at timestamptz not null default now()
);

-- ---------- 5) قواعد الحماية (Row Level Security) ----------
alter table public.profiles              enable row level security;
alter table public.campaigns             enable row level security;
alter table public.site_stats            enable row level security;
alter table public.donations             enable row level security;
alter table public.donation_uses         enable row level security;
alter table public.registration_requests enable row level security;
alter table public.families              enable row level security;
alter table public.family_events         enable row level security;
alter table public.aid_requests          enable row level security;

-- نحذف القواعد القديمة إن وُجدت ثم ننشئها (ليعمل الملف أكثر من مرة)
do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' loop
    execute format('drop policy if exists %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- الملف الشخصي: كل شخص يرى ويعدّل اسمه فقط، ولا يغيّر دوره
create policy "profile_read_own"   on public.profiles for select using (id = auth.uid() or public.is_admin());
create policy "profile_update_own" on public.profiles for update using (id = auth.uid())
  with check (id = auth.uid() and role = public.my_role());
create policy "profile_admin_all"  on public.profiles for all using (public.is_admin()) with check (public.is_admin());

-- الحالات والمشاريع والأرقام: يقرؤها الجميع، وتعدّلها الإدارة فقط
create policy "campaigns_public_read" on public.campaigns  for select using (active or public.is_admin());
create policy "campaigns_admin_write" on public.campaigns  for all    using (public.is_admin()) with check (public.is_admin());
create policy "stats_public_read"     on public.site_stats for select using (true);
create policy "stats_admin_write"     on public.site_stats for all    using (public.is_admin()) with check (public.is_admin());

-- التبرعات: أي زائر يسجل تعهداً (بحالة "تعهد" فقط)، والمتبرع يرى تبرعاته فقط
create policy "donations_insert_pledge" on public.donations for insert
  with check (status = 'pledged' and (donor_id is null or donor_id = auth.uid()));
create policy "donations_read_own"      on public.donations for select using (donor_id = auth.uid() or public.is_admin());
create policy "donations_admin_update"  on public.donations for update using (public.is_admin()) with check (public.is_admin());
create policy "donations_admin_insert"  on public.donations for insert with check (public.is_admin());
create policy "donations_admin_delete"  on public.donations for delete using (public.is_admin());

create policy "uses_read_own" on public.donation_uses for select using (
  public.is_admin() or exists (select 1 from public.donations d where d.id = donation_id and d.donor_id = auth.uid()));
create policy "uses_admin_write" on public.donation_uses for all using (public.is_admin()) with check (public.is_admin());

-- طلبات التسجيل: أي زائر يرسل طلباً، والإدارة وحدها تقرؤها
create policy "reg_insert_anyone" on public.registration_requests for insert with check (status = 'new');
create policy "reg_admin_all"     on public.registration_requests for all using (public.is_admin()) with check (public.is_admin());

-- الأسر: كل أسرة ترى ملفها ومواعيدها وطلباتها فقط
create policy "families_read_own"  on public.families for select using (user_id = auth.uid() or public.is_admin());
create policy "families_admin_all" on public.families for all using (public.is_admin()) with check (public.is_admin());

create policy "events_read_own" on public.family_events for select using (
  public.is_admin() or exists (select 1 from public.families f where f.id = family_id and f.user_id = auth.uid()));
create policy "events_admin_all" on public.family_events for all using (public.is_admin()) with check (public.is_admin());

create policy "aid_read_own" on public.aid_requests for select using (
  public.is_admin() or exists (select 1 from public.families f where f.id = family_id and f.user_id = auth.uid()));
create policy "aid_insert_own" on public.aid_requests for insert with check (
  status = 'new' and exists (select 1 from public.families f where f.id = family_id and f.user_id = auth.uid()));
create policy "aid_admin_all" on public.aid_requests for all using (public.is_admin()) with check (public.is_admin());

-- صلاحيات الدوال
grant execute on function public.campaign_totals()    to anon, authenticated;
grant execute on function public.create_pledge(text, numeric, text, text, text, text) to anon, authenticated;
grant execute on function public.claim_my_donations() to authenticated;

-- ---------- 6) بيانات أولية (توضيحية — عدّلها من Table Editor) ----------
insert into public.campaigns (id, kind, code, title, description, chip, unit, unit_price, goal, sort) values
 ('general', 'general', null, 'حيث الحاجة أشد', 'تُوجَّه إلى أكثر الاحتياجات إلحاحاً.', null, null, null, null, 0),
 ('kafala',  'project', null, 'اكفل يتيماً', 'كفالة شهرية لطفل ينتظر كافلاً في قائمة الانتظار.', 'دائم', 'كفالة شهر', 30000, 21600000, 1),
 ('ramadan', 'project', null, 'سلة رمضان', 'سلة غذائية لكل أسرة مكفولة تكفيها الشهر الكريم.', 'موسم قريب', 'السلة', 85000, 51850000, 2),
 ('eid',     'project', null, 'كسوة العيد', 'ثوب جديد وحذاء لكل يتيم ليفرح مع أقرانه يوم العيد.', 'عيد الفطر', 'كسوة يتيم', 45000, null, 3),
 ('adha',    'project', null, 'مشروع الأضاحي', 'أضحية تُذبح وتوزَّع لحومها على أسر الأيتام صبيحة العيد.', 'عيد الأضحى', 'الأضحية', null, null, 4),
 ('school',  'project', null, 'العام الدراسي', 'رسوم وزي وحقيبة وأدوات لكل يتيم في سن الدراسة.', 'دائم', 'حقيبة كاملة', 60000, null, 5),
 ('waqf',    'waqf',    null, 'تطوير الوقف', 'تطوير وقف المنظمة ليصبح دخلاً دائماً للكفالات.', 'صدقة جارية', 'السهم', 100000, null, 6),
 ('pharmacy','pharmacy',null, 'صيدلية اليتيم', 'دعم مخزون صيدلية اليتيم.', null, null, null, null, 7),
 ('deduct',  'deduct',  null, 'برنامج الاستقطاع الشهري', 'مبلغ ثابت يُستقطع من الراتب شهرياً.', null, null, null, null, 8)
on conflict (id) do nothing;

-- حالات عاجلة توضيحية (بلا أسماء)
insert into public.campaigns (id, kind, code, title, description, goal, raised_offline, sort) values
 ('c027', 'urgent', 'حالة ٠٢٧', 'غسيل كلى منتظم لطفل في التاسعة', 'يحتاج ثلاث جلسات أسبوعياً مع أدوية ومواصلات إلى المستشفى لمدة ستة أشهر.', 4800000, 2950000, 20),
 ('c031', 'urgent', 'حالة ٠٣١', 'عملية قلب لطفلة في السادسة', 'ثقب في القلب، والعملية مقررة خلال شهرين بعد اكتمال تكلفتها.', 9500000, 3100000, 21),
 ('c034', 'urgent', 'حالة ٠٣٤', 'علاج سكري لأخوين يتيمين', 'إنسولين وأشرطة قياس وفحوص دورية لمدة عام كامل.', 2400000, 1720000, 22)
on conflict (id) do nothing;

-- أهداف المشاريع وما جُمع سابقاً (توضيحي؛ لا يغيّر ما عدّلته الإدارة)
update public.campaigns c set
  goal           = coalesce(c.goal, v.goal),
  unit_price     = coalesce(c.unit_price, v.price),
  raised_offline = case when c.raised_offline = 0 then v.got else c.raised_offline end
from (values
  ('ramadan', 51850000, 85000, 18400000), ('eid', 55800000, 45000, 9100000),
  ('adha', 63000000, 420000, 6300000),    ('school', 48000000, 60000, 31500000),
  ('kafala', 21600000, 30000, 12000000),  ('waqf', 150000000, 100000, 27000000)
) as v(id, goal, price, got)
where c.id = v.id;

insert into public.site_stats (key, value, label) values
 ('orphans',  1240, 'يتيماً مكفولاً'),
 ('families', 610,  'أسرة تتلقى كفالة شهرية'),
 ('meds',     3850, 'وصفة صُرفت من صيدلية اليتيم')
on conflict (key) do nothing;

-- =====================================================================
-- 7) لوحة التحكم: محتوى الموقع وأدوات الإدارة
-- =====================================================================
create table if not exists public.site_content (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.site_content enable row level security;
drop policy if exists "content_public_read" on public.site_content;
drop policy if exists "content_admin_write" on public.site_content;
create policy "content_public_read" on public.site_content for select using (true);
create policy "content_admin_write" on public.site_content for all using (public.is_admin()) with check (public.is_admin());

-- الإدارة تسجّل تبرعاً استُلم نقداً أو بتحويل مباشرة بأي حالة
drop policy if exists "donations_admin_insert" on public.donations;
create policy "donations_admin_insert" on public.donations for insert with check (public.is_admin());

-- قائمة المستخدمين ببريدهم (للإدارة فقط)
create or replace function public.admin_users()
returns table (id uuid, email text, phone text, role text, created_at timestamptz, last_sign_in_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  return query
    select u.id, u.email::text, u.phone::text, p.role, u.created_at, u.last_sign_in_at
    from auth.users u join public.profiles p on p.id = u.id
    order by u.created_at desc;
end $$;

-- إيجاد مستخدم ببريده لربطه بملف أسرة (للإدارة فقط)
create or replace function public.admin_find_user(p_email text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare r uuid;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  select id into r from auth.users where lower(email) = lower(trim(p_email));
  return r;
end $$;

revoke execute on function public.admin_users() from anon;
revoke execute on function public.admin_find_user(text) from anon;
grant execute on function public.admin_users() to authenticated;
grant execute on function public.admin_find_user(text) to authenticated;

-- المحتوى الافتراضي (لا يغيّر ما عدّلته من لوحة التحكم)
insert into public.site_content (key, value) values
 ('hero_title', '"معاً نكفل اليتيم"'::jsonb),
 ('hero_highlight', '"حتى يقف على قدميه"'::jsonb),
 ('hero_text', '"منظمة خيرية غير ربحية تكفل الأيتام وترعاهم: كفالة شهرية، وتعليم، وكسوة، وأضاحي، وعلاج، ودواء. نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb),
 ('about_title', '"أكثر من ثلاثين عاماً بجوار الأيتام"'::jsonb),
 ('about_p1', '"منذ تأسيسها قبل أكثر من ثلاثين عاماً، تعمل منظمة الأشعريين لكفالة الأيتام على أن يجد كل يتيم في ولاية نهر النيل من يسنده: دخلاً شهرياً يحفظ كرامة أسرته، ومقعداً في المدرسة، وثوباً جديداً في العيد، ودواءً حين يمرض."'::jsonb),
 ('about_p2', '"اسمنا مستلهم من الأشعريين الذين أثنى عليهم النبي صلى الله عليه وسلم لأنهم كانوا إذا قلّ طعامهم جمعوا ما عندهم واقتسموه بينهم بالسوية؛ وهذا ما نفعله: نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb),
 ('join_title', '"انضم لبرنامج الاستقطاع الشهري"'::jsonb),
 ('join_text', '"إن كنت عاملاً أو موظفاً، يمكنك المشاركة بمبلغ بسيط يُستقطع من راتبك شهرياً عبر الاتفاق القائم مع اتحاد العمال. مبلغ صغير منك، مع زملائك، يكفل يتيماً كاملاً."'::jsonb),
 ('contact_address', '"ولاية نهر النيل"'::jsonb),
 ('contact_phone', '"+249924170090"'::jsonb),
 ('contact_hours', '""'::jsonb),
 ('bank_name', '""'::jsonb),
 ('bank_account', '"9356787"'::jsonb),
 ('bank_holder', '"منظمة الأشعريين لكفالة الأيتام"'::jsonb),
 ('seasons', '[{"t": "حملة رمضان ١٤٤٨هـ", "x": "سلة رمضان للأسر المكفولة — يبدأ الشهر تقريباً خلال", "d": "2027-02-08", "p": "ramadan"}, {"t": "كسوة عيد الفطر", "x": "كسوة العيد لكل يتيم — العيد تقريباً خلال", "d": "2027-03-10", "p": "eid"}, {"t": "أضاحي ١٤٤٨هـ", "x": "اكفل أضحية لأسرة يتيم — عيد الأضحى تقريباً خلال", "d": "2027-05-16", "p": "adha"}]'::jsonb),
 ('programs', '[{"i": "hand", "t": "الكفالة الشهرية", "d": "مبلغ شهري ثابت للأسر المكفولة يعينها على المعيشة ويحفظ كرامتها."}, {"i": "book", "t": "دعم التعليم", "d": "رسوم دراسية وزي مدرسي وحقيبة وأدوات مع بداية كل عام دراسي."}, {"i": "shirt", "t": "كسوة العيد", "d": "ثياب جديدة لكل يتيم مكفول في عيدي الفطر والأضحى."}, {"i": "moon", "t": "مشروع الأضاحي", "d": "لحوم الأضاحي تصل إلى بيوت الأيتام صبيحة يوم العيد."}, {"i": "cross", "t": "المساعدات العلاجية", "d": "دعم العمليات وعلاج الأمراض المزمنة بعد دراسة كل حالة."}, {"i": "pill", "t": "صيدلية اليتيم", "d": "دواء مجاني أو بسعر رمزي للأيتام المسجلين بالمنظمة."}]'::jsonb),
 ('pharmacy', '[{"t": "علاج التهاب لطفل لمدة أسبوع", "a": 8000}, {"t": "دواء ربو لشهر كامل", "a": 25000}, {"t": "علاج سكري الأطفال لشهر", "a": 60000}, {"t": "تموين الصيدلية لأسبوع", "a": 400000}]'::jsonb),
 ('waqf', '[{"t": "الوقف اليوم", "n": 15}, {"t": "بعد المرحلة الأولى", "n": 40}, {"t": "بعد اكتمال التطوير", "n": 85}]'::jsonb)
on conflict (key) do nothing;

-- رقم الحساب ورقم التواصل الفعليان
insert into public.site_content (key, value) values
 ('bank_account', '"9356787"'::jsonb), ('contact_phone', '"+249924170090"'::jsonb)
on conflict (key) do update set value = excluded.value, updated_at = now();

-- =====================================================================
-- 8) محتوى التعريف بالمنظمة + صندوق الرسائل
-- =====================================================================
create table if not exists public.messages (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  phone      text not null,
  subject    text,
  body       text not null,
  status     text not null default 'new' check (status in ('new','replied','closed')),
  created_at timestamptz not null default now()
);
alter table public.messages enable row level security;
drop policy if exists "msg_insert_anyone" on public.messages;
drop policy if exists "msg_admin_all" on public.messages;
create policy "msg_insert_anyone" on public.messages for insert with check (status = 'new' and length(body) < 4000);
create policy "msg_admin_all" on public.messages for all using (public.is_admin()) with check (public.is_admin());

-- نصوص وقوائم جديدة من نشرة المنظمة
insert into public.site_content (key, value) values
 ('org_name', '"منظمة الأشعريين للتكافل وكفالة الأيتام"'::jsonb),
 ('secretary', '"مصطفى العوض أحمد"'::jsonb),
 ('verse', '"وَأَمَّا الْيَتِيمَ فَلَا تَقْهَرْ"'::jsonb),
 ('hadith_ash', '"إن الأشعريين إذا أرملوا في الغزو أو قلّ في أيديهم الطعام، جمعوا ما عندهم في ثوب واحد ثم اقتسموه بالسوية، فهم مني وأنا منهم."'::jsonb),
 ('needs_title', '"ماذا يحتاج اليتيم؟"'::jsonb),
 ('needs_text', '"مع غلاء المعيشة يحتاج اليتيم وأسرته إلى سند ثابت لا ينقطع. هذه أكثر الاحتياجات التي تصلنا كل شهر، وتبرعك يذهب إلى واحدة منها مباشرة."'::jsonb),
 ('needs', '[{"i": "hand", "t": "لقمة العيش", "d": "كفالة شهرية تعين الأسرة على الطعام والسكن.", "p": "kafala"}, {"i": "book", "t": "مقعد في المدرسة", "d": "رسوم وزي وحقيبة وأدوات مع كل عام دراسي.", "p": "school"}, {"i": "cross", "t": "علاج ودواء", "d": "عمليات وأمراض مزمنة ودواء من صيدلية اليتيم.", "p": "pharmacy"}, {"i": "shirt", "t": "فرحة العيد", "d": "كسوة جديدة ولحم أضحية في العيدين.", "p": "eid"}]'::jsonb),
 ('journey', '[{"y": "١٩٩٤م", "t": "البداية في مدينة عطبرة بكفالة ٣٠ يتيماً من العاملين في إدارة الكهرباء والمياه."}, {"y": "٢٠١٠م", "t": "مشروع كساء العيد العاشر للأيتام (١٤٣١هـ)."}, {"y": "٢٠١٤م", "t": "مشروع كساء الأيتام (١٤٣٥هـ)، واتساع الشراكات داخل السودان وخارجه."}, {"y": "اليوم", "t": "مكاتب في ولايات نهر النيل والخرطوم وشمال دارفور والنيل الأبيض."}]'::jsonb),
 ('goals', '[{"t": "استنفار المجتمع المسلم أفراداً وجماعات وكيانات ومؤسسات ومصالح حكومية وقطاعاً خاصاً لتبنّي كفالة الأيتام ورعايتهم."}, {"t": "نشر فكرة الوقف لمصلحة الأيتام."}, {"t": "إشاعة روح التكافل والتراحم بين المسلمين."}]'::jsonb),
 ('means', '[{"t": "تعظيم القليل من الصدقات لما يقابلها من عظيم الثواب، فقليل متصل خير من كثير منقطع."}, {"t": "العمل على كفالات شهرية ثابتة للأيتام القُصّر."}, {"t": "المساهمة في توفير العلاج والسكن لأسر الأيتام."}, {"t": "توفير الكساء للأيتام في مناسبات الأعياد."}, {"t": "السعي لإيجاد وظائف للأيتام الخريجين بالتنسيق مع لجنة الاختيار."}]'::jsonb),
 ('partners', '[{"t": "جمعية الشارقة الخيرية — الإمارات", "d": "كفالة دائمة لـ٢٥٠ يتيماً، وجهازا غسيل كلى لمستشفى عطبرة، وكيس فرحة الصائم لـ٢٠٠ أسرة يتيم، و٢٠٠٠ مصحف للمساجد والخلاوي."}, {"t": "هيئة الإغاثة الإسلامية — السعودية", "d": "كفالة ٤٠٠ يتيم، وزيارات سنوية لتوزيع الكفالات على الأيتام بولاية نهر النيل."}, {"t": "اتحاد عمال ولاية نهر النيل", "d": "استقطاع شهري من جميع العاملين لصالح المنظمة."}, {"t": "نقابة الهيئة القومية لعمال كهرباء السودان", "d": "استقطاع شهري من جميع العاملين لصالح المنظمة."}, {"t": "نقابة عمال هيئة سكك حديد السودان", "d": "استقطاع شهري من جميع العاملين لصالح المنظمة."}]'::jsonb),
 ('branches', '[{"t": "نهر النيل"}, {"t": "الخرطوم"}, {"t": "شمال دارفور"}, {"t": "النيل الأبيض"}]'::jsonb)
on conflict (key) do nothing;

-- تحديث النصوص التي لم تُعدَّل من لوحة التحكم إلى النسخة الجديدة
update public.site_content c set value = v.nv, updated_at = now()
from (values
 ('hero_text', '"منظمة خيرية غير ربحية تكفل الأيتام وترعاهم: كفالة شهرية، وتعليم، وكسوة، وأضاحي، وعلاج، ودواء. نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb, '"منظمة خيرية غير ربحية بدأت في عطبرة عام ١٩٩٤م، تكفل الأيتام وترعى أسرهم: كفالة شهرية، وتعليم، وكسوة، وأضاحي، وعلاج، ودواء. نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb),
 ('about_title', '"أكثر من ثلاثين عاماً بجوار الأيتام"'::jsonb, '"من فكرة صغيرة في عطبرة إلى منظمة في أربع ولايات"'::jsonb),
 ('about_p1', '"منذ تأسيسها قبل أكثر من ثلاثين عاماً، تعمل منظمة الأشعريين لكفالة الأيتام على أن يجد كل يتيم في ولاية نهر النيل من يسنده: دخلاً شهرياً يحفظ كرامة أسرته، ومقعداً في المدرسة، وثوباً جديداً في العيد، ودواءً حين يمرض."'::jsonb, '"بدأت الفكرة عام ١٩٩٤م في مدينة عطبرة، حين اتفق العاملون في إدارة الكهرباء والمياه على كفالة ثلاثين يتيماً من رواتبهم. ثم كبرت الفكرة لتصبح منظمة للتكافل وكفالة الأيتام، لها مكاتب في عدد من الولايات، وتقوم على سُنّة الاستقطاع الشهري من العاملين، وعلى شراكات مع جهات خيرية داخل السودان وخارجه."'::jsonb),
 ('about_p2', '"اسمنا مستلهم من الأشعريين الذين أثنى عليهم النبي صلى الله عليه وسلم لأنهم كانوا إذا قلّ طعامهم جمعوا ما عندهم واقتسموه بينهم بالسوية؛ وهذا ما نفعله: نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb, '"اسمنا مستلهم من الأشعريين الذين أثنى عليهم النبي صلى الله عليه وسلم، لأنهم كانوا إذا قلّ طعامهم جمعوا ما عندهم واقتسموه بينهم بالسوية. وهذا ما نفعله: نجمع القليل من الكثيرين ليصل إلى من يحتاجه."'::jsonb),
 ('join_text', '"إن كنت عاملاً أو موظفاً، يمكنك المشاركة بمبلغ بسيط يُستقطع من راتبك شهرياً عبر الاتفاق القائم مع اتحاد العمال. مبلغ صغير منك، مع زملائك، يكفل يتيماً كاملاً."'::jsonb, '"على هذه السُّنّة قامت المنظمة: مبلغ بسيط يُستقطع من راتبك شهرياً عبر الاتفاقات القائمة مع اتحادات ونقابات العمال. مبلغ صغير منك، مع زملائك، يكفل يتيماً كاملاً."'::jsonb)
) as v(key, ov, nv)
where c.key = v.key and c.value = v.ov;

-- =====================================================================
-- 9) صلاحيات الجداول (مشاريع Supabase الجديدة لا تمنحها تلقائياً)
--    قواعد الحماية RLS تبقى هي التي تحدد من يرى ماذا.
-- =====================================================================
grant usage on schema public to anon, authenticated;
grant select on public.campaigns, public.site_content, public.site_stats to anon;
grant insert on public.registration_requests, public.messages to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant execute on function public.campaign_totals(), public.create_pledge(text, numeric, text, text, text, text) to anon, authenticated;
grant execute on function public.claim_my_donations(), public.is_admin(), public.my_role(), public.admin_users(), public.admin_find_user(text) to authenticated;
alter default privileges in schema public grant select, insert, update, delete on tables to authenticated;

-- حذف جمعية الشارقة وهيئة الإغاثة من قائمة الشركاء (يمكن إضافة الشركاء من لوحة التحكم)
update public.site_content
set value = (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements(value) x
             where x->>'t' not like '%الشارقة%' and x->>'t' not like '%الإغاثة%'),
    updated_at = now()
where key = 'partners';

update public.site_content set value = '"اتحادات ونقابات عمالية تقوم على سُنّة الاستقطاع الشهري، وجهات داعمة تشاركنا رعاية الأيتام."'::jsonb, updated_at = now()
where key = 'partners_text' and value = '"جهات خيرية داخل السودان وخارجه، واتحادات ونقابات عمالية تقوم على سُنّة الاستقطاع الشهري."'::jsonb;

-- أيقونات للمسيرة (إن لم تُعدَّل من لوحة التحكم)
update public.site_content set value = '[{"i": "sprout", "y": "١٩٩٤م", "t": "البداية في مدينة عطبرة بكفالة ٣٠ يتيماً من العاملين في إدارة الكهرباء والمياه."}, {"i": "shirt", "y": "٢٠١٠م", "t": "مشروع كساء العيد العاشر للأيتام (١٤٣١هـ)."}, {"i": "handshake", "y": "٢٠١٤م", "t": "مشروع كساء الأيتام (١٤٣٥هـ)، واتساع الشراكات داخل السودان وخارجه."}, {"i": "map", "y": "اليوم", "t": "مكاتب في ولايات نهر النيل والخرطوم وشمال دارفور والنيل الأبيض."}]'::jsonb, updated_at = now()
where key = 'journey' and not (value::text like '%"i"%');

-- =====================================================================
-- 10) نموذج تسجيل الأسرة المفصّل + حفظ المستندات
-- =====================================================================
alter table public.registration_requests
  add column if not exists deceased_name   text,
  add column if not exists death_date      date,
  add column if not exists death_cert_path text,
  add column if not exists children        jsonb not null default '[]'::jsonb;

alter table public.families
  add column if not exists deceased_name text,
  add column if not exists death_date    date,
  add column if not exists children      jsonb not null default '[]'::jsonb,
  add column if not exists request_id    uuid;

-- مخزن خاص للمستندات (غير عام): حد الملف 5 ميغابايت، صور أو PDF فقط
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('family-docs', 'family-docs', false, 5242880,
        array['image/jpeg','image/png','image/webp','image/heic','application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- أي زائر يرفع مستنداً، ولا يقرأ المستندات ولا يعدّلها إلا الإدارة
drop policy if exists "family_docs_upload" on storage.objects;
drop policy if exists "family_docs_admin_read" on storage.objects;
drop policy if exists "family_docs_admin_delete" on storage.objects;
create policy "family_docs_upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'family-docs');
create policy "family_docs_admin_read" on storage.objects for select to authenticated
  using (bucket_id = 'family-docs' and public.is_admin());
create policy "family_docs_admin_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'family-docs' and public.is_admin());

grant insert on public.registration_requests to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;

-- =====================================================================
-- 11) الحماية من الإرسال الآلي: حدود يومية لكل رقم هاتف وحد عام في الساعة
-- =====================================================================
create or replace function public.limit_submissions() returns trigger
language plpgsql security definer set search_path = public as $$
declare per_phone int; per_hour int; ph text;
begin
  if public.is_admin() then return new; end if;   -- الإدارة بلا حدود
  ph := regexp_replace(coalesce(new.phone, ''), '\D', '', 'g');
  if TG_TABLE_NAME = 'registration_requests' then
    select count(*) into per_phone from public.registration_requests
      where regexp_replace(phone, '\D', '', 'g') = ph and created_at > now() - interval '1 day';
    select count(*) into per_hour from public.registration_requests where created_at > now() - interval '1 hour';
    if per_phone >= 3 or per_hour >= 40 then raise exception 'submission limit reached'; end if;
  elsif TG_TABLE_NAME = 'messages' then
    select count(*) into per_phone from public.messages
      where regexp_replace(phone, '\D', '', 'g') = ph and created_at > now() - interval '1 day';
    select count(*) into per_hour from public.messages where created_at > now() - interval '1 hour';
    if per_phone >= 5 or per_hour >= 60 then raise exception 'submission limit reached'; end if;
  elsif TG_TABLE_NAME = 'donations' then
    select count(*) into per_phone from public.donations
      where regexp_replace(phone, '\D', '', 'g') = ph and created_at > now() - interval '1 day';
    select count(*) into per_hour from public.donations where created_at > now() - interval '1 hour' and status = 'pledged';
    if per_phone >= 10 or per_hour >= 120 then raise exception 'submission limit reached'; end if;
  end if;
  return new;
end $$;

drop trigger if exists limit_reg on public.registration_requests;
create trigger limit_reg before insert on public.registration_requests for each row execute function public.limit_submissions();
drop trigger if exists limit_msg on public.messages;
create trigger limit_msg before insert on public.messages for each row execute function public.limit_submissions();
drop trigger if exists limit_don on public.donations;
create trigger limit_don before insert on public.donations for each row execute function public.limit_submissions();

-- طول النصوص المقبولة من الزوار
alter table public.registration_requests drop constraint if exists reg_len;
alter table public.registration_requests add constraint reg_len check (length(coalesce(notes,'')) < 2000 and length(guardian_name) < 200 and jsonb_array_length(children) <= 15) not valid;
alter table public.messages drop constraint if exists msg_len;
alter table public.messages add constraint msg_len check (length(name) < 200 and length(phone) < 40) not valid;


-- =====================================================================
-- 12) المرحلة الثانية: الأخبار والأنشطة + الدخول بالهاتف + إشعارات المتبرعين
-- =====================================================================

-- ---------- الأخبار والأنشطة ----------
create table if not exists public.news (
  id         uuid primary key default gen_random_uuid(),
  title      text not null,
  body       text,
  image_path text,
  news_date  date not null default current_date,
  published  boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.news enable row level security;
drop policy if exists "news_public_read" on public.news;
drop policy if exists "news_admin_all" on public.news;
create policy "news_public_read" on public.news for select using (published or public.is_admin());
create policy "news_admin_all" on public.news for all using (public.is_admin()) with check (public.is_admin());
grant select on public.news to anon;
grant select, insert, update, delete on public.news to authenticated;

-- مخزن عام لصور الأخبار (الصور تُعرض للجميع، ولا يرفعها أو يحذفها إلا المدير)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('news-images', 'news-images', true, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists "news_img_admin_insert" on storage.objects;
drop policy if exists "news_img_admin_delete" on storage.objects;
drop policy if exists "news_img_admin_update" on storage.objects;
create policy "news_img_admin_insert" on storage.objects for insert to authenticated with check (bucket_id = 'news-images' and public.is_admin());
create policy "news_img_admin_update" on storage.objects for update to authenticated using (bucket_id = 'news-images' and public.is_admin());
create policy "news_img_admin_delete" on storage.objects for delete to authenticated using (bucket_id = 'news-images' and public.is_admin());

-- ---------- ربط ملف الأسرة ببريد أو رقم هاتف ----------
create or replace function public.admin_find_user(p_email text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare r uuid; d text;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if position('@' in p_email) > 0 then
    select id into r from auth.users where lower(email) = lower(trim(p_email));
  else
    d := regexp_replace(p_email, '\D', '', 'g');
    if d like '0%' then d := '249' || substr(d, 2); end if;
    select id into r from auth.users where regexp_replace(coalesce(phone,''), '\D', '', 'g') = d;
  end if;
  return r;
end $$;

-- عند الدخول بالهاتف: يُربط بالتبرعات المسجلة بالرقم نفسه (بصيغة 09… أو +249…)
create or replace function public.claim_my_donations() returns int
language plpgsql security definer set search_path = public as $$
declare p text; m text; n int;
begin
  select regexp_replace(coalesce(phone,''), '\D', '', 'g'), lower(email) into p, m from auth.users where id = auth.uid();
  if coalesce(p,'') = '' and m is null then return 0; end if;
  update public.donations set donor_id = auth.uid()
   where donor_id is null
     and ((m is not null and lower(email) = m)
       or (p <> '' and (regexp_replace(phone, '\D', '', 'g') = p
                        or '249' || substr(regexp_replace(phone, '\D', '', 'g'), 2) = p)));
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------- إشعار المتبرع بالبريد عند استلام تبرعه وعند صرفه ----------
-- يحتاج مفتاح Resend محفوظاً في الخزنة باسم resend_api_key (انظر التعليمات)
create extension if not exists pg_net;

create or replace function public.notify_donor() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  to_email text; key text; camp text; uses text; subj text; head text; msg text; html text;
begin
  if new.status = old.status or new.status not in ('confirmed','spent') then return new; end if;
  to_email := coalesce(nullif(new.email,''), (select email from auth.users where id = new.donor_id));
  if to_email is null then return new; end if;
  select decrypted_secret into key from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  if key is null then return new; end if;
  select title into camp from public.campaigns where id = new.campaign_id;

  if new.status = 'confirmed' then
    subj := 'استلمنا تبرعك — جزاك الله خيراً';
    head := 'وصل تبرعك إلى المنظمة';
    msg  := 'نشكرك على تبرعك بمبلغ <b>' || to_char(new.amount, 'FM999,999,999') || ' ج.س</b> لـ«' || coalesce(camp, 'المنظمة') ||
            '». تأكدنا من استلامه، وسنخبرك حين يُصرف وأين.';
  else
    select string_agg('<li>' || replace(replace(note, '<', '&lt;'), '>', '&gt;') || ' — ' || to_char(amount, 'FM999,999,999') || ' ج.س</li>', '' order by spent_on)
      into uses from public.donation_uses where donation_id = new.id;
    subj := 'صُرف تبرعك — هذا أثره';
    head := 'وصل تبرعك إلى مستحقيه';
    msg  := 'تبرعك بمبلغ <b>' || to_char(new.amount, 'FM999,999,999') || ' ج.س</b> لـ«' || coalesce(camp, 'المنظمة') || '» صُرف كالتالي:' ||
            coalesce('<ul>' || uses || '</ul>', '<p>تفاصيل الصرف متاحة في حسابك على الموقع.</p>');
  end if;

  html := '<div dir="rtl" style="font-family:Tahoma,Arial,sans-serif;max-width:540px;margin:auto;padding:24px;color:#1d2614">' ||
          '<h2 style="color:#2e4714;margin:0 0 4px">منظمة الأشعريين للتكافل وكفالة الأيتام</h2>' ||
          '<h3 style="color:#557a2a;margin:0 0 16px">' || head || '</h3>' ||
          '<p>السلام عليكم ورحمة الله،</p><p>' || msg || '</p>' ||
          '<p style="color:#5b6450;font-size:13px">الرقم المرجعي: ' || coalesce(new.ref, '') || '</p>' ||
          '<p style="margin:22px 0"><a href="https://ashariyeen.com/#portal" style="background:#557a2a;color:#fff;padding:11px 24px;border-radius:8px;text-decoration:none;font-weight:bold">عرض تبرعاتي في حسابي</a></p>' ||
          '<p style="color:#5b6450;font-size:13px">«أنا وكافل اليتيم كهاتين في الجنة»<br>ashariyeen.com</p></div>';

  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || key, 'Content-Type', 'application/json'),
      body := jsonb_build_object('from', 'منظمة الأشعريين <info@ashariyeen.com>', 'to', jsonb_build_array(to_email),
                                 'subject', subj, 'html', html, 'reply_to', 'info@ashariyeen.com'));
  exception when others then
    raise warning 'notify_donor failed: %', sqlerrm;   -- لا يمنع حفظ التبرع إن فشل الإرسال
  end;
  return new;
end $$;

drop trigger if exists donation_status_email on public.donations;
create trigger donation_status_email after update of status on public.donations
  for each row execute function public.notify_donor();


-- =====================================================================
-- 13) إشعار الدفع (رقم العملية + صورة الإشعار) وتسريع لوحة التحكم
-- =====================================================================

-- ---------- أعمدة الإشعار في التبرعات ----------
alter table public.donations add column if not exists txn_no     text;
alter table public.donations add column if not exists receipt_path text;
alter table public.donations add column if not exists receipt_at timestamptz;
create index if not exists donations_txn_no_idx on public.donations (txn_no);
create index if not exists donations_status_idx on public.donations (status, created_at desc);

-- يرسل المتبرع رقم العملية وصورة الإشعار (يُشترط تطابق الرقم المرجعي ورقم الهاتف)
create or replace function public.submit_receipt(p_ref text, p_phone text, p_txn text, p_path text)
returns text language plpgsql security definer set search_path = public as $$
declare d public.donations;
begin
  p_txn := nullif(trim(p_txn), '');
  if p_txn is null or length(p_txn) > 60 then raise exception 'رقم العملية غير صالح'; end if;
  if p_path is not null and p_path not like 'receipts/' || upper(trim(p_ref)) || '/%' and p_path not like upper(trim(p_ref)) || '/%' then
    raise exception 'مسار الملف غير صالح';
  end if;
  select * into d from public.donations
   where upper(ref) = upper(trim(p_ref))
     and right(regexp_replace(phone, '\D', '', 'g'), 9) = right(regexp_replace(p_phone, '\D', '', 'g'), 9);
  if d.id is null then raise exception 'لم نجد تبرعاً بهذا الرقم المرجعي ورقم الهاتف'; end if;
  if d.status <> 'pledged' then raise exception 'تم تأكيد هذا التبرع مسبقاً'; end if;
  if d.receipt_at is not null and d.receipt_at > now() - interval '1 minute' then raise exception 'submission limit reached'; end if;
  update public.donations set txn_no = p_txn, receipt_path = coalesce(p_path, receipt_path), receipt_at = now() where id = d.id;
  return d.ref;
end $$;
grant execute on function public.submit_receipt(text, text, text, text) to anon, authenticated;

-- مخزن خاص لصور الإشعارات: يرفع إليه أي زائر، ولا يقرؤه إلا المدير
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 5242880,
        array['image/jpeg','image/png','image/webp','image/heic','application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists "receipts_upload" on storage.objects;
drop policy if exists "receipts_admin_read" on storage.objects;
drop policy if exists "receipts_admin_delete" on storage.objects;
create policy "receipts_upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'receipts');
create policy "receipts_admin_read" on storage.objects for select to authenticated
  using (bucket_id = 'receipts' and public.is_admin());
create policy "receipts_admin_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and public.is_admin());

-- ---------- تسريع: فحص صلاحية المدير مرة واحدة لكل طلب بدل كل صف ----------
do $$
declare r record; q text; w text; s text;
begin
  for r in select * from pg_policies
           where schemaname in ('public', 'storage')
             and (coalesce(qual, '') ~ '(is_admin|my_role)\(\)' or coalesce(with_check, '') ~ '(is_admin|my_role)\(\)')
  loop
    q := r.qual; w := r.with_check;
    if coalesce(q, '') ~* 'select (public\.)?(is_admin|my_role)\(\)' or coalesce(w, '') ~* 'select (public\.)?(is_admin|my_role)\(\)' then
      continue;
    end if;
    q := regexp_replace(q, '(public\.)?(is_admin|my_role)\(\)', '(select public.\2())', 'g');
    w := regexp_replace(w, '(public\.)?(is_admin|my_role)\(\)', '(select public.\2())', 'g');
    s := format('alter policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
    if q is not null then s := s || ' using (' || q || ')'; end if;
    if w is not null then s := s || ' with check (' || w || ')'; end if;
    execute s;
  end loop;
end $$;
