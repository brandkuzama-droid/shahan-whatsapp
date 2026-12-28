-- تحديد وقت بدء الحملة الموزعة (بعد 2-auto-send.sql)
begin;
alter table campaigns add column starts_at timestamptz;

create or replace function campaign_set_status(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s timestamptz := nullif(p->>'starts_at','')::timestamptz;
begin
  perform need_role(true);
  if p->>'status' not in ('sending','paused') then raise exception 'حالة غير صحيحة'; end if;
  if s is not null and (s < now() - interval '5 minutes' or s > now() + interval '30 days') then
    raise exception 'اختر وقت بدء قادمًا خلال 30 يومًا'; end if;
  update campaigns set status = p->>'status', pause_reason = null,
    starts_at = coalesce(s, starts_at),
    started_at = case when p->>'status' = 'sending' then coalesce(s, started_at, now()) else started_at end,
    deadline = case when p->>'status' <> 'sending' or spread_hours is null then deadline
      when s is not null then s + make_interval(hours => spread_hours)
      else greatest(coalesce(deadline, now() + make_interval(hours => spread_hours)), now() + interval '2 hours') end
    where id = (p->>'id')::bigint and status <> 'done';
  return '{"ok":true}';
end $$;

create or replace function campaigns_list(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
    select c.id, c.name, c.template_name, c.tag, c.status, c.pause_reason, c.created_at, c.spread_hours, c.deadline, c.hour_from > 0 as daytime, c.starts_at,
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

create or replace function svc_due(p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = public as $$
declare c campaigns; q int; done_n int; bad int; outs int; m int; n int; res jsonb := '[]'; h int := extract(hour from now() at time zone 'Asia/Riyadh');
begin
  for c in select * from campaigns where status = 'sending' and spread_hours is not null
    and (starts_at is null or starts_at <= now()) order by id loop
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
commit;
