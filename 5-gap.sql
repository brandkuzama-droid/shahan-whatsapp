-- الفاصل بين الرسائل من ثانية واحدة إلى 60 ثانية (بعد 4-duration.sql)
begin;
alter table campaigns drop constraint if exists campaigns_gap_seconds_check;
alter table campaigns add constraint campaigns_gap_seconds_check check (gap_seconds between 1 and 60);
commit;
