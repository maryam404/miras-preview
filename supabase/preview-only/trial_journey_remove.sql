-- TRIAL PROJECT ONLY: removes the trial menu functions and the sample content.
-- Journey progress in sample workshops is deleted with them. Invitations and
-- replies stay. Reset the trial guests first so no trial attendance remains.
begin;
do $$
begin
  if exists (select 1 from miras_private.workshop_registrations r
             join miras_private.workshops s on s.id = r.workshop_id
             where s.is_sample and r.attended_at is not null
               and r.device_label is distinct from 'preview_only_trial') then
    raise exception 'trial_remove_refused: a real attendance exists in a sample workshop';
  end if;
end $$;

delete from miras_private.workshop_registrations r
 using miras_private.workshops s where s.id = r.workshop_id and s.is_sample;
delete from miras_private.workshops where is_sample;
delete from miras_private.certificate_templates where is_sample;

drop function public.preview_only_journey_state(bigint);
drop function public.preview_only_trial_session(bigint, bigint, boolean);
drop function public.preview_only_trial_workshop(bigint, bigint);
drop function public.preview_only_trial_open_evaluation(bigint);
drop function public.preview_only_trial_reset(bigint);

create or replace function miras_private.journey_now(p_invitation_id bigint)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select now();
$$;
drop table miras_private.preview_only_journey;
commit;
