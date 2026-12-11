-- RZ-004: enforce that each lesson/request references a student in the same schedule.
-- Existing rows were checked for cross-schedule mismatches before applying this migration.
ALTER TABLE public.v2_students
  ADD CONSTRAINT v2_students_schedule_id_id_key UNIQUE (schedule_id, id);

ALTER TABLE public.v2_lessons
  ADD CONSTRAINT v2_lessons_schedule_student_fkey
  FOREIGN KEY (schedule_id, student_id)
  REFERENCES public.v2_students (schedule_id, id)
  ON DELETE CASCADE;

ALTER TABLE public.v2_booking_requests
  ADD CONSTRAINT v2_booking_requests_schedule_student_fkey
  FOREIGN KEY (schedule_id, student_id)
  REFERENCES public.v2_students (schedule_id, id)
  ON DELETE CASCADE;
