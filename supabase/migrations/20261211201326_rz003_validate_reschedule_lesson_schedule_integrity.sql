-- RZ-003: require the lesson to belong to both the token's student and schedule.
-- Also lock the lesson row and reject rescheduling a lesson whose time has passed.
CREATE OR REPLACE FUNCTION public.v2_create_reschedule_request(
  p_token uuid,
  p_lesson_id uuid,
  p_new_date date,
  p_new_time time without time zone
)
RETURNS public.v2_booking_requests
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_student public.v2_students;
  v_schedule public.v2_schedules;
  v_lesson public.v2_lessons;
  v_pending_count integer;
  v_taken boolean;
  v_open boolean;
  v_req public.v2_booking_requests;
BEGIN
  SELECT * INTO v_student
  FROM public.v2_students
  WHERE access_token = p_token
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Невірне посилання';
  END IF;

  SELECT * INTO v_schedule
  FROM public.v2_schedules
  WHERE id = v_student.schedule_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Розклад для учня не знайдено';
  END IF;

  IF v_student.archived_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      errcode = 'P0002',
      message = 'STUDENT_ARCHIVED: Доступ до запису й перенесення уроків призупинено. Зверніться до вчителя для відновлення можливості надсилати запити.';
  END IF;

  SELECT count(*) INTO v_pending_count
  FROM public.v2_booking_requests
  WHERE schedule_id = v_student.schedule_id
    AND student_id = v_student.id
    AND status = 'pending';

  IF v_pending_count >= 2 THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = format('MAX_PENDING_REQUESTS: У вас уже %s запити(ів) на розгляді з 2. Дочекайтеся рішення вчителя щодо поданих запитів.', v_pending_count);
  END IF;

  -- Lock the lesson and require the full student/schedule relationship.
  -- Separate foreign keys do not guarantee that lesson.schedule_id matches
  -- the schedule assigned to the student.
  SELECT * INTO v_lesson
  FROM public.v2_lessons
  WHERE id = p_lesson_id
    AND student_id = v_student.id
    AND schedule_id = v_student.schedule_id
  FOR UPDATE;

  IF NOT FOUND THEN
    -- Keep the response generic for nonexistent, foreign-student and
    -- cross-schedule lesson IDs.
    RAISE EXCEPTION 'Урок не знайдено';
  END IF;

  IF v_lesson.status <> 'planned' THEN
    RAISE EXCEPTION 'Переносити можна лише заплановані уроки';
  END IF;

  -- Enforce the same "not already started" rule on the server as the UI.
  IF (v_lesson.lesson_date::timestamp + v_lesson.lesson_time)
       <= (now() AT TIME ZONE v_schedule.timezone) THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = 'REQUEST_LESSON_TIME_IN_PAST: Не можна перенести урок, час якого вже минув.';
  END IF;

  IF extract(hour FROM p_new_time)::int < v_schedule.min_hour
     OR extract(hour FROM p_new_time)::int > v_schedule.max_hour THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = format('REQUEST_TIME_OUT_OF_RANGE: Доступний час для перенесення: %s:00–%s:00.', lpad(v_schedule.min_hour::text,2,'0'), lpad(v_schedule.max_hour::text,2,'0'));
  END IF;

  IF (p_new_date::timestamp + p_new_time)
       <= (now() AT TIME ZONE v_schedule.timezone) THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = 'REQUEST_TIME_IN_PAST: Не можна запросити минулий час для перенесення.';
  END IF;

  IF extract(hour FROM p_new_time)::int < v_schedule.default_open_hour THEN
    SELECT EXISTS(
      SELECT 1
      FROM public.v2_slot_overrides s
      WHERE s.schedule_id = v_student.schedule_id
        AND s.slot_date = p_new_date
        AND s.slot_time = p_new_time
        AND s.is_open = true
    ) INTO v_open;
  ELSE
    SELECT NOT EXISTS(
      SELECT 1
      FROM public.v2_slot_overrides s
      WHERE s.schedule_id = v_student.schedule_id
        AND s.slot_date = p_new_date
        AND s.slot_time = p_new_time
        AND s.is_open = false
    ) INTO v_open;
  END IF;

  IF NOT v_open THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = 'REQUEST_SLOT_CLOSED: Обраний час зараз закритий для перенесення.';
  END IF;

  SELECT EXISTS(
    SELECT 1
    FROM public.v2_lessons
    WHERE schedule_id = v_student.schedule_id
      AND lesson_date = p_new_date
      AND lesson_time = p_new_time
  ) OR EXISTS(
    SELECT 1
    FROM public.v2_booking_requests
    WHERE schedule_id = v_student.schedule_id
      AND status = 'pending'
      AND new_date = p_new_date
      AND new_time = p_new_time
  ) INTO v_taken;

  IF v_taken THEN
    RAISE EXCEPTION USING
      errcode = 'P0001',
      message = 'REQUEST_SLOT_PENDING_OR_BUSY: Цей час уже зайнято або очікує підтвердження.';
  END IF;

  INSERT INTO public.v2_booking_requests
    (schedule_id, student_id, request_type, lesson_id, old_date, old_time, new_date, new_time)
  VALUES
    (v_student.schedule_id, v_student.id, 'reschedule', v_lesson.id, v_lesson.lesson_date, v_lesson.lesson_time, p_new_date, p_new_time)
  RETURNING * INTO v_req;

  INSERT INTO public.v2_audit_log (schedule_id, actor_type, actor_student_id, action, meta)
  VALUES (
    v_student.schedule_id,
    'student',
    v_student.id,
    format('%s запросив(ла) перенесення уроку з %s %s на %s %s', v_student.name, v_lesson.lesson_date, v_lesson.lesson_time, p_new_date, p_new_time),
    jsonb_build_object('requestId', v_req.id)
  );

  RETURN v_req;
END;
$function$;
