-- ============================================================================
-- TRIAL PROJECT ONLY: the eight sessions with sample questions and certificate
-- texts (release 1.02.1). Replaces the 1.02 sample workshops.
-- Progress of trial guests inside the replaced sample workshops goes with them.
-- Invitations, links, replies and hall check-ins are not touched.
-- Questions and certificates are examples (is_sample). Seats are not decided yet,
-- so capacity stays empty. Never run it on the official project.
-- Remove with: trial_journey_remove.sql
-- ============================================================================
do $$
declare
  v_event bigint;
  v_w bigint;
  v_row record;
begin
  select id into strict v_event from miras_private.events where season_event_id = 9;
  if exists (select 1 from miras_private.workshops where not is_sample) then
    raise exception 'trial_data_refused: real sessions already exist';
  end if;
  if exists (select 1 from miras_private.workshop_registrations r
             where r.attended_at is not null and r.device_label is distinct from 'preview_only_trial') then
    raise exception 'trial_data_refused: a real attendance exists in a sample session';
  end if;

  delete from miras_private.journey_notices n
   using miras_private.workshops s where split_part(n.notice_key, ':', 2) = s.id::text;
  delete from miras_private.workshop_registrations;
  delete from miras_private.workshops;
  delete from miras_private.certificate_templates where is_sample;

  for v_row in
    select * from (values
      ('workshop', 'تصميم رحلة الحاج وتحسين نقاط الخدمة', 'مقدمة الجلسة 1', 'قاعة 1', '10:00', '12:00'),
      ('workshop', 'بناء إجراءات مؤشرات وجودة الأداء (المراجعة الداخلية)', 'مقدمة الجلسة 2', 'قاعة 2', '10:00', '12:00'),
      ('workshop', 'تحويل الفكرة إلى مبادرة قابلة للتطبيق', 'مقدمة الجلسة 3', 'قاعة 1', '13:00', '15:00'),
      ('workshop', 'إدارة فرق العمل وجودة الأداء', 'مقدمة الجلسة 4', 'قاعة 2', '13:00', '15:00'),
      ('paper', 'إثراء تجربة الحاج الثقافية', 'مقدمة الجلسة 5', 'المسرح', '10:30', '11:30'),
      ('paper', 'من الاحتياج الميداني إلى المبادرة النوعية', 'مقدمة الجلسة 6', 'المسرح', '11:30', '12:30'),
      ('paper', 'التقنية في تجويد الخدمة', 'مقدمة الجلسة 7', 'المسرح', '13:00', '14:00'),
      ('paper', 'الريادة والابتكار في تقديم الخدمة', 'مقدمة الجلسة 8', 'المسرح', '14:00', '15:00')
    ) t(kind, title, presenter, room, starts, ends)
  loop
    insert into miras_private.workshops (event_id, kind, title, presenter, room, starts_at, ends_at, capacity, is_sample)
    values (v_event, v_row.kind, v_row.title, v_row.presenter, v_row.room,
      ('2027-01-16 ' || v_row.starts || ':00+03')::timestamptz, ('2027-01-16 ' || v_row.ends || ':00+03')::timestamptz, null, true)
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
    (v_event, 'workshop', 'شهادة {النوع}', 'تشهد مراس أثر الموسم بأن', 'أكمل متطلبات «{الجلسة}»',
      'تقديم {المقدمة}، ضمن لقاء الخبرات', 'السبت 16 يناير 2027، مكة المكرمة', true);
end $$;
