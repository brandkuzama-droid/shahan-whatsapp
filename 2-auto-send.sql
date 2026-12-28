-- الإرسال الموزع تلقائيًا (بعد 1-database.sql)
begin;
alter table campaigns add column spread_hours int check (spread_hours between 1 and 168),
  add column started_at timestamptz, add column deadline timestamptz,
  add column hour_from int not null default 0, add column hour_to int not null default 24;

create table cron_key (id int primary key default 1 check (id = 1), key text not null);
alter table cron_key enable row level security;
revoke all on cron_key from anon, authenticated;
insert into cron_key (key) values (replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''));

-- دقائق الإرسال المتاحة بين وقتين، حسب ساعات العمل بتوقيت الرياض
create function active_minutes(a timestamptz, b timestamptz, hf int, ht int) returns int
language sql stable set search_path = public as $$
  select coalesce(sum(greatest(0, extract(epoch from
    least(b at time zone 'Asia/Riyadh', d + make_interval(hours => ht)) -
    greatest(a at time zone 'Asia/Riyadh', d + make_interval(hours => hf))) / 60)), 0)::int
  from generate_series(date_trunc('day', a at time zone 'Asia/Riyadh'), b at time zone 'Asia/Riyadh', interval '1 day') d
$$;

create or replace function campaign_create(p jsonb) returns jsonb
language plpgsql security definer set search_path = public set statement_timeout = '60s' as $$
declare cid bigint; n int; t text := nullif(p->>'tag','');
begin
  perform need_role(true);
  if coalesce(trim(p->>'name'),'') = '' or coalesce(p->>'template_name','') = '' then
    raise exception 'اكتب اسم الحملة واختر القالب'; end if;
  if nullif(p->>'header_type','') is not null and coalesce(p->>'header_url','') !~ '^https://' then
    raise exception 'القالب يحتاج رابط ملف يبدأ بـ https'; end if;
  insert into campaigns (name, template_name, template_lang, body_text, params, named_params, header_type, header_url, tag, created_by, spread_hours, hour_from, hour_to)
  values (trim(p->>'name'), p->>'template_name', p->>'template_lang', coalesce(p->>'body_text',''),
    coalesce(p->'params','[]'), coalesce((p->>'named_params')::boolean, false),
    nullif(p->>'header_type',''), nullif(p->>'header_url',''), t, auth.uid(), nullif(p->>'spread_hours','')::int,
    case when (p->>'daytime')::boolean then 10 else 0 end, case when (p->>'daytime')::boolean then 23 else 24 end)
  returning id into cid;
  insert into recipients (campaign_id, contact_id)
    select cid, id from contacts
    where consent and opted_out_at is null and phone is not null and (t is null or t = any(tags));
  get diagnostics n = row_count;
  if n = 0 then raise exception 'لا يوجد عملاء مؤهلون لهذه الحملة'; end if;
  return jsonb_build_object('id', cid, 'recipients', n);
end $$;

create or replace function campaigns_list(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
    select c.id, c.name, c.template_name, c.tag, c.status, c.pause_reason, c.created_at, c.spread_hours, c.deadline, c.hour_from > 0 as daytime,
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

create or replace function campaign_set_status(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform need_role(true);
  if p->>'status' not in ('sending','paused') then raise exception 'حالة غير صحيحة'; end if;
  update campaigns set status = p->>'status', pause_reason = null,
    started_at = case when p->>'status' = 'sending' then coalesce(started_at, now()) else started_at end,
    deadline = case when p->>'status' = 'sending' and spread_hours is not null
      then greatest(coalesce(deadline, now() + make_interval(hours => spread_hours)), now() + interval '2 hours') else deadline end
    where id = (p->>'id')::bigint and status <> 'done';
  return '{"ok":true}';
end $$;

create or replace function svc_claim(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := (p->>'id')::bigint; c campaigns; room int; res jsonb; want int := least(20, coalesce((p->>'n')::int, 10));
begin
  perform pg_advisory_xact_lock(778201);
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
    if c.spread_hours is null then   -- الموزعة تنتظر وحدها حتى يتاح الحد
      update campaigns set status = 'paused', pause_reason = 'وصلت للحد اليومي. أكمل بعد 24 ساعة.' where id = cid;
    end if;
    return jsonb_build_object('state', 'limit', 'rows', '[]'::jsonb);
  end if;
  with pick as (select id from recipients where campaign_id = cid and status = 'queued' order by id limit least(want, room)),
  upd as (update recipients r set status = 'sending', sent_at = now() from pick where r.id = pick.id returning r.id, r.contact_id)
  select jsonb_agg(jsonb_build_object('rid', u.id, 'phone', k.phone, 'name', k.name)) into res
    from upd u join contacts k on k.id = u.contact_id;
  return jsonb_build_object('state', 'sending', 'campaign', to_jsonb(c), 'rows', res);
end $$;

create function svc_cron_ok(p jsonb) returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(exists (select 1 from cron_key where key = p->>'key'))
$$;

-- الحملات المستحقة الآن وكم ترسل في هذه الدقيقة، مع فحص السلامة
create function svc_due(p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public as $$
declare c campaigns; q int; done_n int; bad int; outs int; m int; n int; res jsonb := '[]'; h int := extract(hour from now() at time zone 'Asia/Riyadh');
begin
  for c in select * from campaigns where status = 'sending' and spread_hours is not null order by id loop
    select count(*) filter (where status = 'queued'),
           count(*) filter (where status in ('sent','delivered','read','failed')),
           count(*) filter (where status = 'failed') into q, done_n, bad from recipients where campaign_id = c.id;
    select count(*) into outs from recipients r join contacts k on k.id = r.contact_id
      where r.campaign_id = c.id and r.sent_at is not null and r.status <> 'skipped' and k.opted_out_at > r.sent_at;
    if done_n >= 100 and bad > done_n * 0.2 then
      perform svc_pause(jsonb_build_object('id', c.id, 'reason', 'توقف تلقائي: أكثر من 20% من الرسائل لم تصل. راجع الأسباب.')); continue;
    end if;
    if done_n >= 100 and outs > done_n * 0.03 then
      perform svc_pause(jsonb_build_object('id', c.id, 'reason', 'توقف تلقائي: أكثر من 3% من العملاء أوقفوا الرسائل. راجع القائمة والنص.')); continue;
    end if;
    if h < c.hour_from or h >= c.hour_to then continue; end if;
    m := greatest(1, active_minutes(now(), c.deadline, c.hour_from, c.hour_to));
    n := least(150, greatest(1, ceil(q::numeric / m)::int));
    if c.started_at > now() - interval '1 hour' then n := least(n, 10); end if;  -- بداية هادئة
    res := res || jsonb_build_object('id', c.id, 'n', n);
  end loop;
  return res;
end $$;

do $$ declare f record; begin
  for f in select p.oid::regprocedure sig, p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace
    and p.proname in ('active_minutes','svc_cron_ok','svc_due') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname like 'svc\_%' then execute format('grant execute on function %s to service_role', f.sig); end if;
  end loop;
end $$;
commit;

-- المؤقت: كل دقيقة، ولا يستدعي الخادم إلا إذا كانت هناك حملة موزعة تعمل
create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.schedule('shahan-auto-send', '* * * * *', $$
  select net.http_post(
    url := 'https://jkmatcqcrxwnnyxwldey.supabase.co/functions/v1/wa-admin',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select key from public.cron_key)),
    body := '{"action":"tick"}'::jsonb, timeout_milliseconds := 60000)
  where exists (select 1 from public.campaigns where status = 'sending' and spread_hours is not null)
$$);
