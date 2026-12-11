-- RZ-002: validate booking request and lesson ownership before approval.
CREATE OR REPLACE FUNCTION public.v2_approve_booking_request(p_request_id uuid)
RETURNS public.v2_lessons
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_req public.v2_booking_requests;
  v_owner uuid;
  v_student public.v2_students;
  v_lesson public.v2_lessons;
BEGIN
  -- Serialize decisions for this request. A second approval will see non-pending status.
  SELECT *
    INTO v_req
    FROM public.v2_booking_requests
   WHERE id = p_request_id
   FOR UPDATE;

  IF NOT FOUND OR v_req.status <> 'pending' THEN
    RAISE EXCEPTION 'Заявку не знайдено або вона вже опрацьована';
  END IF;

  SELECT owner_id
    INTO v_owner
    FROM public.v2_schedules
   WHERE id = v_req.schedule_id
   FOR KEY SHARE;

  IF NOT FOUND OR v_owner IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Немає доступу';
  END IF;

  -- The student must belong to the schedule named by the request.
  SELECT *
    INTO v_student
    FROM public.v2_students
   WHERE id = v_req.student_id
     AND schedule_id = v_req.schedule_id
   FOR KEY SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Учень не належить до вказаного розкладу';
  END IF;

  IF v_student.archived_at IS NOT NULL THEN
    RAISE EXCEPTION 'Не можна підтвердити заявку архівованого учня';
  END IF;

  IF v_req.request_type = 'booking' THEN
    IF v_req.lesson_id IS NOT NULL THEN
      RAISE EXCEPTION 'Некоректна заявка на новий урок';
    END IF;

    INSERT INTO public.v2_lessons (schedule_id, student_id, lesson_date, lesson_time)
    VALUES (v_req.schedule_id, v_req.student_id, v_req.new_date, v_req.new_time)
    RETURNING * INTO v_lesson;

  ELSIF v_req.request_type = 'reschedule' THEN
    IF v_req.lesson_id IS NULL THEN
      RAISE EXCEPTION 'У заявці на перенесення не вказано урок';
    END IF;

    -- Lock the exact lesson before validating and changing it.
    SELECT *
      INTO v_lesson
      FROM public.v2_lessons
     WHERE id = v_req.lesson_id
     FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Урок із заявки не знайдено';
    END IF;

    IF v_lesson.schedule_id IS DISTINCT FROM v_req.schedule_id
       OR v_lesson.student_id IS DISTINCT FROM v_req.student_id THEN
      RAISE EXCEPTION 'Урок не належить учню та розкладу, зазначеним у заявці';
    END IF;

    IF v_lesson.status <> 'planned' THEN
      RAISE EXCEPTION 'Переносити можна лише заплановані уроки';
    END IF;

    IF v_req.old_date IS NULL OR v_req.old_time IS NULL
       OR v_lesson.lesson_date IS DISTINCT FROM v_req.old_date
       OR v_lesson.lesson_time IS DISTINCT FROM v_req.old_time THEN
      RAISE EXCEPTION 'Урок змінився після створення заявки; потрібен новий запит';
    END IF;

    UPDATE public.v2_lessons
       SET lesson_date = v_req.new_date,
           lesson_time = v_req.new_time
     WHERE id = v_req.lesson_id
       AND schedule_id = v_req.schedule_id
       AND student_id = v_req.student_id
       AND status = 'planned'
    RETURNING * INTO v_lesson;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Не вдалося безпечно оновити урок';
    END IF;

  ELSE
    RAISE EXCEPTION 'Невідомий тип заявки';
  END IF;

  UPDATE public.v2_booking_requests
     SET status = 'approved',
         decided_at = now(),
         decided_by = auth.uid()
   WHERE id = p_request_id
     AND status = 'pending';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Заявка вже була опрацьована';
  END IF;

  INSERT INTO public.v2_audit_log (schedule_id, actor_type, action, meta)
  VALUES (
    v_req.schedule_id,
    'teacher',
    'Підтверджено заявку учня',
    jsonb_build_object('requestId', p_request_id)
  );

  RETURN v_lesson;
END;
$function$;
