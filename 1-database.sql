-- منصة واتساب شاهان: قاعدة البيانات
-- الصق الملف كاملًا في Supabase > SQL Editor ثم Run (مرة واحدة، في مشروع جديد)
begin;

create table staff (
  user_id uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  role text not null check (role in ('admin','agent'))
);
create table settings (
  id int primary key default 1 check (id = 1),
  daily_limit int not null default 250 check (daily_limit between 1 and 1000000)
);
insert into settings default values;

create table contacts (
  id bigint generated always as identity primary key,
  phone text unique,
  bsuid text unique,                       -- معرّف واتساب إذا أخفى العميل رقمه
  name text not null default '',
  tags text[] not null default '{}',
  consent boolean not null default false,
  consent_at timestamptz,
  opted_out_at timestamptz,
  last_inbound_at timestamptz,
  last_message_at timestamptz,
  unread int not null default 0,
  created_at timestamptz not null default now(),
  check (phone is not null or bsuid is not null)
);
create index on contacts (last_message_at desc nulls last);
create index on contacts using gin (tags);

create table campaigns (
  id bigint generated always as identity primary key,
  name text not null,
  template_name text not null,
  template_lang text not null,
  body_text text not null default '',
  params jsonb not null default '[]',      -- [{"key":"1","value":"@name"}]
  named_params boolean not null default false,
  header_type text check (header_type in ('image','video','document')),
  header_url text,
  tag text,
  status text not null default 'ready' check (status in ('ready','sending','paused','done')),
  pause_reason text,
  created_at timestamptz not null default now(),
  created_by uuid
);
create table recipients (
  id bigint generated always as identity primary key,
  campaign_id bigint not null references campaigns(id) on delete cascade,
  contact_id bigint not null references contacts(id) on delete cascade,
  status text not null default 'queued' check (status in
    ('queued','sending','accepted','sent','delivered','read','failed','unknown','skipped')),
  wamid text unique,
  error text,
  sent_at timestamptz,
  unique (campaign_id, contact_id)
);
create index on recipients (campaign_id, status);
create index on recipients (sent_at);

create table messages (
  id bigint generated always as identity primary key,
  contact_id bigint not null references contacts(id) on delete cascade,
  direction text not null check (direction in ('in','out')),
  body text not null,
  wamid text unique,
  status text,
  error text,
  sent_by uuid,
  created_at timestamptz not null default now()
);
create index on messages (contact_id, id desc);

-- حالات وصلت قبل أن نحفظ معرّف الرسالة
create table early_status (wamid text primary key, status text not null, error text,
  created_at timestamptz not null default now());

-- لا وصول مباشر لأي جدول: كل شيء يمر عبر الدوال أدناه
alter table staff enable row level security;
alter table settings enable row level security;
alter table contacts enable row level security;
alter table campaigns enable row level security;
alter table recipients enable row level security;
alter table messages enable row level security;
alter table early_status enable row level security;

-- ---------- الصلاحيات ----------
create function need_role(admin_only boolean) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from staff where user_id = auth.uid()
                 and (role = 'admin' or not admin_only)) then
    raise exception 'ليس لديك صلاحية' using errcode = '42501';
  end if;
end $$;

create function norm_phone(raw text) returns text language sql immutable as $$
  select case
    when d ~ '^05\d{8}$'    then '966' || substr(d, 2)
    when d ~ '^5\d{8}$'     then '966' || d
    when d ~ '^96605\d{8}$' then '966' || substr(d, 5)
    when d ~ '^9665\d{8}$'  then d
  end
  from (select regexp_replace(regexp_replace(
    translate(coalesce(raw,''), '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
    '\D', '', 'g'), '^00', '') as d) x
$$;

create function status_rank(s text) returns int language sql immutable as $$
  select coalesce(array_position(array['queued','sending','unknown','accepted','sent','delivered','read'], s), 0)
$$;

create function used_24h() returns int language sql stable security definer set search_path = public as $$
  select count(distinct contact_id)::int from recipients
  where sent_at > now() - interval '24 hours' and status not in ('queued','failed','skipped')
$$;

-- ---------- دوال الواجهة ----------
create function me(p jsonb default '{}') returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', name, 'role', role) from staff where user_id = auth.uid()
$$;

create function dashboard(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return jsonb_build_object(
    'contacts', (select count(*) from contacts),
    'eligible', (select count(*) from contacts where consent and opted_out_at is null and phone is not null),
    'opted_out', (select count(*) from contacts where opted_out_at is not null),
    'unread', (select count(*) from contacts where unread > 0),
    'daily_limit', (select daily_limit from settings),
    'used_24h', used_24h());
end $$;

create function contacts_list(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare q text := trim(coalesce(p->>'q','')); t text := nullif(p->>'tag','');
        num text := regexp_replace(regexp_replace(trim(coalesce(p->>'q','')), '\D', '', 'g'), '^0+', '');
begin
  perform need_role(false);
  return (with f as (
      select * from contacts c
      where (t is null or t = any(c.tags))
        and (q = '' or strpos(lower(c.name), lower(q)) > 0
             or (num <> '' and strpos(c.phone, num) > 0)))
    select jsonb_build_object(
      'total', (select count(*) from f),
      'tags', (select coalesce(jsonb_agg(x order by x), '[]') from (select distinct unnest(tags) x from contacts) s),
      'rows', (select coalesce(jsonb_agg(to_jsonb(r)), '[]') from (
        select id, name, phone, tags, consent, opted_out_at from f
        order by id desc limit 50 offset greatest(0, coalesce((p->>'offset')::int, 0))) r)));
end $$;

create function contacts_import(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t text := nullif(trim(coalesce(p->>'tag','')), ''); ok boolean := coalesce((p->>'consent')::boolean, false);
        n_new int; n_upd int; n_bad int; n_out int;
begin
  perform need_role(true);
  if jsonb_array_length(p->'rows') > 1000 then raise exception 'الحد 1000 صف في كل دفعة'; end if;
  create temp table imp on commit drop as
    select distinct on (phone) phone, name from (
      select norm_phone(r->>'phone') phone,
             left(regexp_replace(trim(coalesce(r->>'name','')), '\s+', ' ', 'g'), 60) as name
      from jsonb_array_elements(p->'rows') r) x
    where phone is not null order by phone, (name = '');
  select count(*) into n_bad from jsonb_array_elements(p->'rows') r where norm_phone(r->>'phone') is null;
  select count(*) into n_out from imp join contacts c using (phone) where c.opted_out_at is not null;
  select count(*) into n_upd from imp join contacts c using (phone);
  insert into contacts as c (phone, name, tags, consent, consent_at)
    select phone, name, case when t is null then '{}'::text[] else array[t] end, ok, case when ok then now() end from imp
  on conflict (phone) do update set
    name = case when excluded.name <> '' then excluded.name else c.name end,
    tags = case when t is null or t = any(c.tags) then c.tags else c.tags || t end,
    consent = c.consent or excluded.consent,
    consent_at = coalesce(c.consent_at, excluded.consent_at);
  select count(*) - n_upd into n_new from imp;
  drop table imp;
  return jsonb_build_object('added', n_new, 'updated', n_upd, 'invalid', n_bad, 'opted_out', n_out);
end $$;

create function contact_optout(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform need_role(false);
  update contacts set opted_out_at = coalesce(opted_out_at, now()) where id = (p->>'id')::bigint;
  return '{"ok":true}';
end $$;

create function audience(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t text := nullif(p->>'tag','');
begin
  perform need_role(true);
  return (select jsonb_build_object(
    'eligible', count(*) filter (where consent and opted_out_at is null),
    'no_consent', count(*) filter (where not consent and opted_out_at is null),
    'opted_out', count(*) filter (where opted_out_at is not null))
    from contacts where phone is not null and (t is null or t = any(tags)));
end $$;

create function campaign_create(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint; n int; t text := nullif(p->>'tag','');
begin
  perform need_role(true);
  if coalesce(trim(p->>'name'),'') = '' or coalesce(p->>'template_name','') = '' then
    raise exception 'اكتب اسم الحملة واختر القالب'; end if;
  if nullif(p->>'header_type','') is not null and coalesce(p->>'header_url','') !~ '^https://' then
    raise exception 'القالب يحتاج رابط ملف يبدأ بـ https'; end if;
  insert into campaigns (name, template_name, template_lang, body_text, params, named_params, header_type, header_url, tag, created_by)
  values (trim(p->>'name'), p->>'template_name', p->>'template_lang', coalesce(p->>'body_text',''),
    coalesce(p->'params','[]'), coalesce((p->>'named_params')::boolean, false),
    nullif(p->>'header_type',''), nullif(p->>'header_url',''), t, auth.uid())
  returning id into cid;
  insert into recipients (campaign_id, contact_id)
    select cid, id from contacts
    where consent and opted_out_at is null and phone is not null and (t is null or t = any(tags));
  get diagnostics n = row_count;
  if n = 0 then raise exception 'لا يوجد عملاء مؤهلون لهذه الحملة'; end if;
  return jsonb_build_object('id', cid, 'recipients', n);
end $$;

create function campaigns_list(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
    select c.id, c.name, c.template_name, c.tag, c.status, c.pause_reason, c.created_at,
      count(r.*) total,
      count(*) filter (where r.status = 'queued') queued,
      count(*) filter (where r.status in ('accepted','sent','delivered','read')) accepted,
      count(*) filter (where r.status in ('delivered','read')) delivered,
      count(*) filter (where r.status = 'read') "read",
      count(*) filter (where r.status = 'failed') failed,
      count(*) filter (where r.status in ('unknown','sending')) unknown,
      count(*) filter (where r.status = 'skipped') skipped
    from campaigns c left join recipients r on r.campaign_id = c.id
    group by c.id order by c.id desc limit 100) x);
end $$;

create function campaign_failures(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
    select c.name, c.phone, r.status, r.error from recipients r join contacts c on c.id = r.contact_id
    where r.campaign_id = (p->>'id')::bigint and r.status in ('failed','unknown') order by r.id limit 200) x);
end $$;

create function campaign_set_status(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform need_role(true);
  if p->>'status' not in ('sending','paused') then raise exception 'حالة غير صحيحة'; end if;
  update campaigns set status = p->>'status', pause_reason = null
    where id = (p->>'id')::bigint and status <> 'done';
  return '{"ok":true}';
end $$;

create function inbox(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
    select c.id, c.name, c.phone, c.unread, c.last_message_at, c.opted_out_at,
      (select left(m.body, 80) from messages m where m.contact_id = c.id order by m.id desc limit 1) preview
    from contacts c where c.last_inbound_at is not null
    order by c.last_message_at desc limit 100) x);
end $$;

create function thread(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := (p->>'id')::bigint;
begin
  perform need_role(false);
  update contacts set unread = 0 where id = cid and unread > 0;
  return (select jsonb_build_object('id', c.id, 'name', c.name, 'phone', c.phone, 'opted_out_at', c.opted_out_at,
    'can_reply', coalesce(c.last_inbound_at > now() - interval '24 hours', false),
    'messages', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from (
      select id, direction, body, status, error, created_at from messages where contact_id = cid order by id desc limit 100) x))
    from contacts c where c.id = cid);
end $$;

create function settings_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform need_role(true);
  update settings set daily_limit = (p->>'daily_limit')::int where id = 1;
  return '{"ok":true}';
end $$;

-- ---------- دوال الخادم فقط (service_role) ----------
create function svc_role(p jsonb) returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb((select role from staff where user_id = (p->>'uid')::uuid))
$$;

-- يحجز دفعة للإرسال؛ لا يتجاوز الحد اليومي ولا يحجز العميل مرتين
create function svc_claim(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := (p->>'id')::bigint; c campaigns; room int; res jsonb;
begin
  perform pg_advisory_xact_lock(778201);
  -- إرسال انقطع قبل معرفة نتيجته: لا نعيده حتى لا يصل العميل مرتين
  update recipients set status = 'unknown', error = 'انقطع الإرسال قبل تأكيد النتيجة'
    where status = 'sending' and sent_at < now() - interval '5 minutes';
  select * into c from campaigns where id = cid;
  if c.id is null or c.status <> 'sending' then return jsonb_build_object('state', coalesce(c.status,'missing'), 'rows', '[]'::jsonb); end if;
  update recipients r set status = 'skipped', error = 'ألغى الاشتراك' from contacts k
    where r.campaign_id = cid and r.status = 'queued' and k.id = r.contact_id and k.opted_out_at is not null;
  if not exists (select 1 from recipients where campaign_id = cid and status = 'queued') then
    if not exists (select 1 from recipients where campaign_id = cid and status = 'sending') then
      update campaigns set status = 'done' where id = cid;
      return jsonb_build_object('state', 'done', 'rows', '[]'::jsonb);
    end if;
    return jsonb_build_object('state', 'waiting', 'rows', '[]'::jsonb);
  end if;
  room := (select daily_limit from settings) - used_24h();
  if room <= 0 then
    update campaigns set status = 'paused', pause_reason = 'وصلت للحد اليومي. أكمل بعد 24 ساعة.' where id = cid;
    return jsonb_build_object('state', 'limit', 'rows', '[]'::jsonb);
  end if;
  with pick as (select id from recipients where campaign_id = cid and status = 'queued' order by id limit least(10, room)),
  upd as (update recipients r set status = 'sending', sent_at = now() from pick where r.id = pick.id returning r.id, r.contact_id)
  select jsonb_agg(jsonb_build_object('rid', u.id, 'phone', k.phone, 'name', k.name)) into res
    from upd u join contacts k on k.id = u.contact_id;
  return jsonb_build_object('state', 'sending', 'campaign', to_jsonb(c), 'rows', res);
end $$;

create function svc_finish(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare rid bigint := (p->>'rid')::bigint; st text := p->>'status'; w text := nullif(p->>'wamid',''); e early_status; who bigint;
begin
  if st = 'queued' then   -- لم تُرسل بسبب مشكلة في الحساب: تعود للانتظار
    update recipients set status = 'queued', sent_at = null where id = rid and status = 'sending';
    return '{"ok":true}';
  end if;
  update recipients set status = st, wamid = w, error = p->>'error' where id = rid returning contact_id into who;
  if w is not null then
    insert into messages (contact_id, direction, body, wamid, status) values (who, 'out', p->>'body', w, st);
    update contacts set last_message_at = now() where id = who;
    delete from early_status where wamid = w returning * into e;
    if e.wamid is not null then
      perform svc_status(jsonb_build_object('wamid', w, 'status', e.status, 'error', e.error));
    end if;
  end if;
  return '{"ok":true}';
end $$;

create function svc_pause(p jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  update campaigns set status = 'paused', pause_reason = left(p->>'reason', 300)
    where id = (p->>'id')::bigint and status = 'sending';
  return '{"ok":true}';
end $$;

create function svc_status(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w text := p->>'wamid'; s text := p->>'status'; er text := p->>'error'; cid bigint;
begin
  if s not in ('sent','delivered','read','failed') then return '{"ok":true}'; end if;
  if not exists (select 1 from messages where wamid = w) then
    delete from early_status where created_at < now() - interval '2 days';
    insert into early_status as x (wamid, status, error) values (w, s, er)
      on conflict (wamid) do update set status = excluded.status, error = excluded.error
      where excluded.status = 'failed' or status_rank(excluded.status) > status_rank(x.status);
    return '{"ok":true}';
  end if;
  -- نربط معرّف واتساب بالعميل حتى نعرفه لو أخفى رقمه وطلب الإيقاف
  if nullif(p->>'bsuid','') is not null then
    select contact_id into cid from messages where wamid = w;
    if exists (select 1 from contacts where bsuid = p->>'bsuid' and id <> cid and opted_out_at is not null) then
      update contacts set opted_out_at = coalesce(opted_out_at, now()) where id = cid;
    elsif not exists (select 1 from contacts where bsuid = p->>'bsuid') then
      update contacts set bsuid = p->>'bsuid' where id = cid and bsuid is null;
    end if;
  end if;
  update messages set status = s, error = er where wamid = w and coalesce(status,'') <> 'failed'
    and case when s = 'failed' then status not in ('delivered','read') else status_rank(s) > status_rank(status) end;
  update recipients set status = s, error = er where wamid = w and status <> 'failed'
    and case when s = 'failed' then status not in ('delivered','read') else status_rank(s) > status_rank(status) end;
  return '{"ok":true}';
end $$;

-- يجد العميل بالرقم أو بمعرّف واتساب، أو ينشئه
create function svc_contact(ph text, bs text, nm text) returns bigint
language plpgsql security definer set search_path = public as $$
declare cid bigint;
begin
  perform pg_advisory_xact_lock(hashtext(coalesce(ph, bs)));
  select id into cid from contacts where phone = ph;
  if cid is null then select id into cid from contacts where bsuid = bs; end if;
  if cid is null then
    insert into contacts (phone, bsuid, name) values (ph, bs, left(coalesce(nm,''), 60)) returning id into cid;
  else
    update contacts c set bsuid = coalesce(c.bsuid, case when not exists (select 1 from contacts where bsuid = bs) then bs end),
      phone = coalesce(c.phone, case when not exists (select 1 from contacts where phone = ph) then ph end),
      name = case when c.name = '' then left(coalesce(nm,''), 60) else c.name end where c.id = cid;
  end if;
  return cid;
end $$;

create function svc_inbound(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint; k text; act text := null; ts timestamptz := least(now(), coalesce(to_timestamp((p->>'ts')::bigint), now()));
begin
  cid := svc_contact(nullif(p->>'phone',''), nullif(p->>'bsuid',''), p->>'name');
  insert into messages (contact_id, direction, body, wamid, created_at)
    values (cid, 'in', left(p->>'body', 4000), p->>'wamid', ts) on conflict (wamid) do nothing;
  if not found then return '{"duplicate":true}'; end if;
  update contacts set last_inbound_at = greatest(last_inbound_at, ts), last_message_at = now(), unread = unread + 1 where id = cid;
  k := lower(trim(regexp_replace(translate(coalesce(p->>'body',''), 'أإآ.!؟', 'ااا'), '\s+', ' ', 'g')));
  if k in ('ايقاف','ايقاف الرسائل','ايقاف العروض','وقف','الغاء','الغاء الاشتراك','stop','unsubscribe') then
    act := 'optout';
    update contacts set opted_out_at = coalesce(opted_out_at, now()) where id = cid;
  elsif k in ('اشتراك','start') then
    act := 'optin';
    update contacts set opted_out_at = null, consent = true, consent_at = now() where id = cid;
  end if;
  return jsonb_build_object('contact_id', cid, 'action', act);
end $$;

-- العميل أوقف/أعاد الرسائل التسويقية من داخل واتساب
create function svc_preference(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := svc_contact(nullif(p->>'phone',''), nullif(p->>'bsuid',''), '');
begin
  if p->>'value' = 'stop' then
    update contacts set opted_out_at = coalesce(opted_out_at, now()) where id = cid;
  elsif p->>'value' = 'resume' then
    update contacts set opted_out_at = null, consent = true, consent_at = now() where id = cid;
  end if;
  return '{"ok":true}';
end $$;

create function svc_reply_target(p jsonb) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('phone', phone, 'bsuid', bsuid,
    'open', coalesce(last_inbound_at > now() - interval '24 hours', false)) from contacts where id = (p->>'id')::bigint
$$;

create function svc_log_reply(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w text := p->>'wamid'; e early_status;
begin
  insert into messages (contact_id, direction, body, wamid, status, sent_by)
    values ((p->>'id')::bigint, 'out', p->>'body', w, 'accepted', nullif(p->>'uid','')::uuid);
  update contacts set last_message_at = now() where id = (p->>'id')::bigint;
  delete from early_status where wamid = w returning * into e;
  if e.wamid is not null then
    perform svc_status(jsonb_build_object('wamid', w, 'status', e.status, 'error', e.error)); end if;
  return '{"ok":true}';
end $$;

-- لإضافة موظف: select add_staff('email@example.com', 'الاسم', 'admin');  أو 'agent'
create function add_staff(email_in text, name_in text, role_in text) returns text
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  select id into u from auth.users where lower(email) = lower(trim(email_in));
  if u is null then raise exception 'أنشئ المستخدم أولًا من Authentication > Users'; end if;
  insert into staff values (u, name_in, role_in)
    on conflict (user_id) do update set name = excluded.name, role = excluded.role;
  return 'تمت الإضافة';
end $$;

-- ---------- من يستدعي ماذا ----------
do $$ declare f record; begin
  for f in select p.oid::regprocedure sig, p.proname from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.proname = any(array[
      'need_role','norm_phone','status_rank','used_24h','me','dashboard','contacts_list','contacts_import','contact_optout',
      'audience','campaign_create','campaigns_list','campaign_failures','campaign_set_status','inbox','thread','settings_save',
      'svc_role','svc_claim','svc_finish','svc_pause','svc_status','svc_contact','svc_inbound','svc_preference',
      'svc_reply_target','svc_log_reply','add_staff'])
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname like 'svc\_%' then
      execute format('grant execute on function %s to service_role', f.sig);
    elsif f.proname not in ('add_staff','need_role','norm_phone','status_rank','used_24h') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;
commit;
