-- ============================================================================
-- TRIAL PROJECT ONLY: sample workshops, questions and certificate texts.
-- Everything here is an example taken from the approved prototype and is shown
-- to the guest with the word «مثال». Never run it on the official project.
-- Remove with: trial_journey_remove.sql
-- ============================================================================
do $$
declare
  v_event bigint;
  v_w bigint;
  v_row record;
begin
  select id into strict v_event from miras_private.events where season_event_id = 9;
  if exists (select 1 from miras_private.workshops where event_id = v_event) then
    raise exception 'trial_data_refused: workshops already exist';
  end if;

  for v_row in
    select * from (values
      ('ورشة مثال 1', 'غرفة التدريب 1', '2027-01-16 11:00:00+03'::timestamptz, '2027-01-16 12:00:00+03'::timestamptz, 30),
      -- 0 seats: full for everyone except VIP guests
      ('ورشة مثال 2', 'غرفة التدريب 2', '2027-01-16 11:00:00+03', '2027-01-16 12:00:00+03', 0),
      ('ورشة مثال 3', 'غرفة التدريب 1', '2027-01-16 12:30:00+03', '2027-01-16 13:30:00+03', 30)
    ) t(title, room, starts_at, ends_at, capacity)
  loop
    insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, capacity, is_sample)
    values (v_event, v_row.title, v_row.room, v_row.starts_at, v_row.ends_at, v_row.capacity, true)
    returning id into v_w;

    insert into miras_private.workshop_questions (workshop_id, sort_order, prompt, options, correct_index) values
      (v_w, 1, 'أي مما يلي معيار قابل للقياس؟',
        array['الرد على الطلب خلال 10 دقائق', 'تقديم خدمة ممتازة', 'إرضاء الجميع دائمًا'], 0),
      (v_w, 2, 'متى نجمع ملاحظات المستفيدات؟',
        array['بعد انتهاء الموسم فقط', 'أثناء الخدمة وبعدها', 'عند الشكوى فقط'], 1);
  end loop;

  insert into miras_private.certificate_templates
    (event_id, kind, heading, intro, statement, subtitle, date_line, is_sample) values
    (v_event, 'event', 'شهادة حضور', 'تشهد مراس أثر الموسم بأن', 'شرّفنا بحضور «لقاء الخبرات»',
      'لجودة الخدمات بمنشآت حجاج الداخل، الأقسام النسائية', 'السبت 16 يناير 2027، مكة المكرمة', true),
    (v_event, 'workshop', 'شهادة ورشة', 'تشهد مراس أثر الموسم بأن', 'أكمل متطلبات «{الورشة}»',
      'ضمن لقاء الخبرات', 'السبت 16 يناير 2027، مكة المكرمة', true);
end $$;
