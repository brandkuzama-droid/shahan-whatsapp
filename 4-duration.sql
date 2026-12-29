-- مدة الإرسال من ساعة إلى أسبوع، أو فاصل ثابت من 10 إلى 60 ثانية (بعد 3-schedule.sql)
begin;
alter table campaigns add column gap_seconds int check (gap_seconds between 10 and 60);
alter table campaigns drop constraint if exists campaigns_spread_hours_check;
alter table campaigns add constraint campaigns_spread_hours_check
  check (spread_hours >= 1 and (gap_seconds is not null or spread_hours <= 168));
create index on recipients (campaign_id, sent_at desc);

create or replace function campaign_create(p jsonb) returns jsonb
language plpgsql security definer set search_path = public set statement_timeout = '60s' as $$
declare cid bigint; n int; g int := nullif(p->>'gap_seconds','')::int; t text := nullif(p->>'tag','');
begin
  perform need_role(true);
  if coalesce(trim(p->>'name'),'') = '' or coalesce(p->>'template_name','') = '' then
    raise exception 'اكتب اسم الحملة واختر القالب'; end if;
  if nullif(p->>'header_type','') is not null and coalesce(p->>'header_url','') !~ '^https://' then
    raise exception 'القالب يحتاج رابط ملف يبدأ بـ https'; end if;
  insert into campaigns (name, template_name, template_lang, body_text, params, named_params, header_type, header_url, tag, created_by, spread_hours, gap_seconds, hour_from, hour_to)
  values (trim(p->>'name'), p->>'template_name', p->>'template_lang', coalesce(p->>'body_text',''),
    coalesce(p->'params','[]'), coalesce((p->>'named_params')::boolean, false),
    nullif(p->>'header_type',''), nullif(p->>'header_url',''), t, auth.uid(), case when g is null then nullif(p->>'spread_hours','')::int else 1 end, g,
    case when (p->>'daytime')::boolean then 10 else 0 end, case when (p->>'daytime')::boolean then 23 else 24 end)
  returning id into cid;
  insert into recipients (campaign_id, contact_id)
    select cid, id from contacts
    where consent and opted_out_at is null and phone is not null and (t is null or t = any(tags));
  get diagnostics n = row_count;
  if n = 0 then raise exception 'لا يوجد عملاء مؤهلون لهذه الحملة'; end if;
  if g is not null then update campaigns set spread_hours = greatest(1, ceil(n * g / 3600.0)) where id = cid; end if;
  return jsonb_build_object('id', cid, 'recipients', n);
end $$;

create or replace function campaigns_list(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
    select c.id, c.name, c.template_name, c.tag, c.status, c.pause_reason, c.created_at, c.spread_hours, c.deadline, c.hour_from > 0 as daytime, c.starts_at, c.gap_seconds,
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

create or replace function svc_claim(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := (p->>'id')::bigint; c campaigns; room int; res jsonb; want int := least(20, coalesce((p->>'n')::int, 10)); prev timestamptz;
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
  if c.gap_seconds is not null then   -- فاصل ثابت: رسالة واحدة، ولا تسبق وقتها
    select max(sent_at) into prev from recipients where campaign_id = cid;
    if prev + make_interval(secs => c.gap_seconds) > clock_timestamp() then
      return jsonb_build_object('state', 'gap', 'rows', '[]'::jsonb,
        'wait_ms', ceil(extract(epoch from prev + make_interval(secs => c.gap_seconds) - clock_timestamp()) * 1000));
    end if;
    want := 1;
  end if;
  room := (select daily_limit from settings) - used_24h();
  if room <= 0 then
    if c.spread_hours is null then   -- الموزعة تنتظر وحدها حتى يتاح الحد
      update campaigns set status = 'paused', pause_reason = 'وصلت للحد اليومي. أكمل بعد 24 ساعة.' where id = cid;
    end if;
    return jsonb_build_object('state', 'limit', 'rows', '[]'::jsonb);
  end if;
  with pick as (select id from recipients where campaign_id = cid and status = 'queued' order by id limit least(want, room)),
  upd as (update recipients r set status = 'sending', sent_at = clock_timestamp() from pick where r.id = pick.id returning r.id, r.contact_id)
  select jsonb_agg(jsonb_build_object('rid', u.id, 'phone', k.phone, 'name', k.name)) into res
    from upd u join contacts k on k.id = u.contact_id;
  return jsonb_build_object('state', 'sending', 'campaign', to_jsonb(c), 'rows', res);
end $$;

create or replace function svc_due(p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public as $$
declare c campaigns; q int; done_n int; bad int; outs int; m int; n int; tot int; res jsonb := '[]'; h int := extract(hour from now() at time zone 'Asia/Riyadh');
begin
  for c in select * from campaigns where status = 'sending' and spread_hours is not null
    and (starts_at is null or starts_at <= now()) order by id loop
    select count(*), count(*) filter (where status = 'queued'),
           count(*) filter (where status in ('sent','delivered','read','failed')),
           count(*) filter (where status = 'failed') into tot, q, done_n, bad from recipients where campaign_id = c.id;
    select count(*) into outs from recipients r join contacts k on k.id = r.contact_id
      where r.campaign_id = c.id and r.sent_at is not null and r.status <> 'skipped' and k.opted_out_at > r.sent_at;
    if done_n >= 100 and bad > done_n * 0.2 then
      perform svc_pause(jsonb_build_object('id', c.id, 'reason', 'توقف تلقائي: أكثر من 20% من الرسائل لم تصل. راجع الأسباب.')); continue;
    end if;
    if done_n >= 100 and outs > done_n * 0.03 then
      perform svc_pause(jsonb_build_object('id', c.id, 'reason', 'توقف تلقائي: أكثر من 3% من العملاء أوقفوا الرسائل. راجع القائمة والنص.')); continue;
    end if;
    if h < c.hour_from or h >= c.hour_to then continue; end if;
    if c.gap_seconds is not null then res := res || jsonb_build_object('id', c.id, 'n', 1, 'gap', c.gap_seconds); continue; end if;
    m := active_minutes(now(), c.deadline, c.hour_from, c.hour_to);
    -- بعد انتهاء المدة نكمل الباقي بالسرعة المعتادة، لا دفعة واحدة
    if m < 1 then m := greatest(1, least(c.spread_hours * 60, q * c.spread_hours * 60 / greatest(1, tot))); end if;
    n := least(150, greatest(1, ceil(q::numeric / m)::int));
    if c.started_at > now() - least(interval '1 hour', make_interval(mins => c.spread_hours * 6)) then n := least(n, 10); end if;  -- بداية هادئة
    res := res || jsonb_build_object('id', c.id, 'n', n);
  end loop;
  return res;
end $$;
commit;
