-- Deterministic policy: business days, working hours, DST, eligibility.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned

-- 2026-11-30 is a Monday.
SELECT aiceo_test.check('policy', 'Mon -> next Mon is 5 business days',
  aiceo.business_days_since('2026-11-30 10:00+00', '2026-12-07 10:00+00', 'UTC', NULL, aiceo.policy()) = 5);
SELECT aiceo_test.check('policy', 'Fri -> Mon is 1 business day',
  aiceo.business_days_since('2026-12-04 16:00+00', '2026-12-07 09:30+00', 'UTC', NULL, aiceo.policy()) = 1);
SELECT aiceo_test.check('policy', 'dates are evaluated in the person timezone',
  aiceo.business_days_since('2026-12-01 23:30+00', '2026-12-02 01:00+00', 'Asia/Tokyo', NULL, aiceo.policy()) = 0
  AND aiceo.business_days_since('2026-12-01 23:30+00', '2026-12-02 01:00+00', 'America/New_York', NULL, aiceo.policy()) = 0);

INSERT INTO aiceo.holidays(day, name) VALUES ('2026-12-03', 'test holiday') ON CONFLICT DO NOTHING;
SELECT aiceo_test.check('policy', 'holidays are not business days',
  aiceo.business_days_since('2026-11-30 10:00+00', '2026-12-07 10:00+00', 'UTC', NULL, aiceo.policy()) = 4);
DELETE FROM aiceo.holidays WHERE name = 'test holiday';

SELECT aiceo_test.check('policy', 'working hours: Wed 10:00 local',
  aiceo.in_working_hours('2026-12-02 15:00+00', 'America/New_York', NULL, aiceo.policy()));
SELECT aiceo_test.check('policy', 'not working hours: Wed 18:00 local',
  NOT aiceo.in_working_hours('2026-12-02 23:00+00', 'America/New_York', NULL, aiceo.policy()));
SELECT aiceo_test.check('policy', 'not working hours: Saturday',
  NOT aiceo.in_working_hours('2026-12-05 15:00+00', 'America/New_York', NULL, aiceo.policy()));
-- DST: New York switches on 2026-03-08. 09:00 local is 14:00Z before and 13:00Z after.
SELECT aiceo_test.check('policy', 'DST: 09:30 EDT on Mon 2026-03-09 is working time',
  aiceo.in_working_hours('2026-03-09 13:30+00', 'America/New_York', NULL, aiceo.policy()));
SELECT aiceo_test.check('policy', 'DST: next start after Fri 18:00 EST is Mon 09:00 EDT',
  aiceo.next_working_start('2026-03-06 23:00+00', 'America/New_York', NULL, aiceo.policy()) = '2026-03-09 13:00+00');

SELECT aiceo_test.check('policy', 'policy update rejects unknown keys',
  cardinality(aiceo.update_policy('{"send_to_everyone": true}')) > 0);
SELECT aiceo_test.check('policy', 'policy update rejects bad hours',
  cardinality(aiceo.update_policy('{"working_hours_start": "18:00", "working_hours_end": "09:00"}')) > 0);
SELECT aiceo_test.check('policy', 'policy update accepts valid patch',
  cardinality(aiceo.update_policy('{"cooldown_hours": 48}')) = 0);
