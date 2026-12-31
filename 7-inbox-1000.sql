-- المحادثات حتى 1000 بدل 100، مع جلب الجديد فقط (since) بين كل تحديث كامل وآخر
begin;
create or replace function inbox(p jsonb default '{}') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform need_role(false);
  return (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
    select c.id, c.name, c.phone, c.unread, c.last_message_at, c.opted_out_at,
      (select left(m.body, 80) from messages m where m.contact_id = c.id order by m.id desc limit 1) preview
    from contacts c where c.last_inbound_at is not null
      and (nullif(p->>'since','') is null or c.last_message_at >= (p->>'since')::timestamptz)
    order by c.last_message_at desc limit greatest(1, least(coalesce((p->>'limit')::int, 100), 1000))) x);
end $$;

create or replace function thread(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cid bigint := (p->>'id')::bigint;
begin
  perform need_role(false);
  update contacts set unread = 0 where id = cid and unread > 0;
  return (select jsonb_build_object('id', c.id, 'name', c.name, 'phone', c.phone, 'opted_out_at', c.opted_out_at,
    'can_reply', coalesce(c.last_inbound_at > now() - interval '24 hours', false),
    'messages', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from (
      select id, direction, body, status, error, created_at from messages where contact_id = cid order by id desc limit 1000) x))
    from contacts c where c.id = cid);
end $$;
commit;
