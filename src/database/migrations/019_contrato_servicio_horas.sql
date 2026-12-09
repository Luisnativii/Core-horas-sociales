-- Contrato compartido con ServicioHorasSociales.
SET LOCAL lock_timeout = '5s';

ALTER TABLE public.hour_movements
    ADD COLUMN categoria_horas text,
    ADD COLUMN aplicativo_origen text,
    ADD CONSTRAINT ck_hour_movements_categoria
        CHECK (categoria_horas IN ('HABILIDADES_BLANDAS','TERRITORIO','PROFESIONALIZANTES')),
    ADD CONSTRAINT ck_hour_movements_aplicativo_origen
        CHECK (aplicativo_origen IN ('CORE','SERVICIO'));

ALTER TABLE public.institutions
    ADD COLUMN contacto_extension text,
    ADD CONSTRAINT ck_institutions_contacto_extension CHECK (
        contacto_extension IS NULL
        OR (contacto_extension ~ '[^[:space:]]' AND telefono IS NOT NULL)
    );

-- Los clientes anteriores editan el teléfono sin enviar una extensión.
CREATE FUNCTION public.fn_institution_update_phone() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    IF NEW.telefono IS NULL THEN
        NEW.contacto_extension := NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_institution_update_phone
BEFORE UPDATE OF telefono ON public.institutions
FOR EACH ROW EXECUTE FUNCTION public.fn_institution_update_phone();

ALTER TABLE public.projects
    DROP CONSTRAINT ck_projects_estado,
    ADD CONSTRAINT ck_projects_estado
        CHECK (estado IN ('BORRADOR','ACTIVO','PAUSADO','FINALIZADO','CANCELADO','ABANDONADO'));

-- El alta siempre genera la clasificación inicial. El rol que crea el proyecto solo
-- necesita su permiso habitual de INSERT en projects.
CREATE OR REPLACE FUNCTION public.fn_projects_clasificacion_inicial()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    INSERT INTO public.project_classifications (project_id, clasificacion)
    VALUES (NEW.id, CASE WHEN NEW.naturaleza = 'INTERNA' THEN 'SS_INTERNO' ELSE 'SS_EXTERNO' END)
    ON CONFLICT DO NOTHING;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.fn_projects_clasificacion_inicial() FROM PUBLIC;

-- Servicio edita la naturaleza sin acceso directo al catálogo de clasificaciones.
-- Los triggers del Core derivan projects.naturaleza de SS_INTERNO.
CREATE FUNCTION public.fn_servicio_project_naturaleza(p_project_id uuid, p_naturaleza text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_naturaleza text;
BEGIN
    IF p_naturaleza IS NULL OR p_naturaleza NOT IN ('INTERNA','EXTERNA') THEN
        RAISE EXCEPTION 'Naturaleza inválida' USING ERRCODE = '22023';
    END IF;

    SELECT naturaleza INTO v_naturaleza FROM public.projects
    WHERE id = p_project_id AND estado NOT IN ('FINALIZADO','CANCELADO','ABANDONADO')
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Proyecto no editable' USING ERRCODE = '22023';
    END IF;

    IF v_naturaleza = p_naturaleza THEN
        RETURN;
    END IF;

    IF p_naturaleza = 'INTERNA' THEN
        INSERT INTO public.project_classifications (project_id, clasificacion)
        VALUES (p_project_id, 'SS_INTERNO') ON CONFLICT DO NOTHING;
    ELSE
        DELETE FROM public.project_classifications
        WHERE project_id = p_project_id AND clasificacion = 'SS_INTERNO';
        IF NOT EXISTS (SELECT FROM public.project_classifications WHERE project_id = p_project_id) THEN
            INSERT INTO public.project_classifications (project_id, clasificacion)
            VALUES (p_project_id, 'SS_EXTERNO');
        END IF;
    END IF;
    PERFORM public.fn_project_sync_naturaleza(p_project_id);
END;
$$;
REVOKE ALL ON FUNCTION public.fn_servicio_project_naturaleza(uuid, text) FROM PUBLIC;

-- Las revocaciones de Servicio quedan en la auditoría compartida.
CREATE FUNCTION public.fn_servicio_revocar_hora(p_movimiento uuid, p_estudiante uuid)
RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
AS $$
    DELETE FROM public.hour_movements h
    USING public.project_enrollments e, public.projects p
    WHERE h.id = p_movimiento AND h.aplicativo_origen = 'SERVICIO' AND h.origen = 'MANUAL'
      AND h.enrollment_id = e.id AND e.student_id = p_estudiante AND e.project_id = p.id
      AND e.estado IN ('ASIGNADA','EN_CURSO') AND p.estado = 'ACTIVO'
    RETURNING h.id
$$;
REVOKE ALL ON FUNCTION public.fn_servicio_revocar_hora(uuid, uuid) FROM PUBLIC;

CREATE TABLE public.student_career_periods (
    student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
    career_id uuid NOT NULL REFERENCES public.careers(id),
    faculty_id uuid NOT NULL REFERENCES public.faculties(id),
    valid_from timestamptz,
    valid_until timestamptz,
    actor text,
    reason text,
    CHECK (valid_from IS NULL OR valid_until IS NULL OR valid_from < valid_until)
);
CREATE UNIQUE INDEX uq_student_career_period_open
    ON public.student_career_periods (student_id) WHERE valid_until IS NULL;
CREATE INDEX ix_student_career_period_history
    ON public.student_career_periods (student_id, valid_from);

CREATE FUNCTION public.fn_student_career_periods()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    effective_at timestamptz := clock_timestamp();
    previous_start timestamptz;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.career_id = OLD.career_id THEN
            RETURN NEW;
        END IF;
        SELECT valid_from INTO previous_start
        FROM public.student_career_periods
        WHERE student_id = OLD.id AND valid_until IS NULL;
        IF FOUND THEN
            IF previous_start IS NOT NULL THEN
                effective_at := greatest(effective_at, previous_start + interval '1 microsecond');
            END IF;
            UPDATE public.student_career_periods SET valid_until = effective_at
            WHERE student_id = OLD.id AND valid_until IS NULL;
        ELSE
            INSERT INTO public.student_career_periods (student_id, career_id, faculty_id, valid_until)
            SELECT OLD.id, c.id, c.faculty_id, effective_at FROM public.careers c WHERE c.id = OLD.career_id;
        END IF;
    END IF;
    INSERT INTO public.student_career_periods
        (student_id, career_id, faculty_id, valid_from, actor, reason)
    SELECT NEW.id, c.id, c.faculty_id, effective_at,
           nullif(current_setting('app.actor', true), ''),
           nullif(current_setting('app.career_change_reason', true), '')
    FROM public.careers c WHERE c.id = NEW.career_id;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_student_career_periods() FROM PUBLIC;
CREATE TRIGGER trg_student_career_periods
AFTER INSERT OR UPDATE OF career_id ON public.students
FOR EACH ROW EXECUTE FUNCTION public.fn_student_career_periods();
