-- TRIAL PROJECT ONLY: removes the «حضور تجريبي» functions. Trial check-ins that
-- were not cancelled first stay recorded, so the script refuses while any exist.
begin;
do $$
begin
  if exists (select 1 from miras_private.checkins where device_label = 'preview_only_trial') then
    raise exception 'trial_remove_refused: cancel the trial check-ins first';
  end if;
end $$;
drop function public.preview_only_trial_checkin(bigint);
drop function public.preview_only_cancel_trial_checkin(bigint);
commit;
