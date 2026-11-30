-- =============================================================================
-- Opción B tras scripts/limpiar-duplicado-fgr-33-34.sql (revisión 30/11/2026).
--
-- Reinserta en FISCALIA GENERAL DE LA REPUBLICA 524/33 las 19 participaciones que borró
-- la limpieza, tal como estaban (mismo id, estado, fechas, created_at), a partir de su
-- copia en `auditoria` (actor 'script:limpieza-fgr-33-34'). NO reinserta sus 14
-- movimientos de horas: así el total de participaciones vuelve a cuadrar con el Excel
-- (939) sin volver a contar dos veces las 5,524 h.
--
-- Efecto: 14 de esas participaciones quedan FINALIZADA con 0 h en el 33 (sus horas están
-- en la participación gemela del 34). Si se reimportara `Derecho.pdf`, esas filas saldrían
-- como AJUSTE_HORAS → CONFLICTO que exige decisión: no se vuelven a cargar solas.
--
-- Controles (abortan sin cambiar nada): deben existir exactamente 19 filas auditadas, el
-- proyecto 33 debe seguir sin inscripciones, ningún id ni (estudiante, proyecto) debe
-- existir ya, y cada estudiante debe seguir inscrito en el 34.
-- Queda en `auditoria` con actor 'script:restaurar-insc-fgr-33'.
--
-- Uso:
--   Vista previa (por defecto, ROLLBACK):
--     psql -v ON_ERROR_STOP=1 -f scripts/restaurar-participaciones-fgr-33.sql
--   Aplicar (COMMIT):
--     psql -v ON_ERROR_STOP=1 -v aplicar=1 -f scripts/restaurar-participaciones-fgr-33.sql
-- =============================================================================

\set QUIET on
\pset pager off
\pset footer off
\if :{?aplicar}
\else
  \set aplicar 0
\endif

BEGIN;
SELECT set_config('app.actor', 'script:restaurar-insc-fgr-33', true) \gset

CREATE TEMP TABLE r_filas ON COMMIT DROP AS
SELECT (jsonb_populate_record(NULL::project_enrollments, a.datos_antes)).*
FROM auditoria a
WHERE a.actor = 'script:limpieza-fgr-33-34' AND a.tabla = 'project_enrollments' AND a.operacion = 'DELETE';

CREATE TEMP VIEW r_completaron AS
WITH participantes AS (
    SELECT pe.student_id FROM project_enrollments pe
    WHERE pe.estado IN ('ASIGNADA', 'EN_CURSO', 'FINALIZADA')
      AND EXTRACT(YEAR FROM pe.asignada_en AT TIME ZONE 'America/El_Salvador')::int = 2026
    UNION
    SELECT pe.student_id FROM hour_movements hm JOIN project_enrollments pe ON pe.id = hm.enrollment_id
    WHERE EXTRACT(YEAR FROM hm.fecha_horas)::int = 2026
), horas AS (
    SELECT pe.student_id, sum(hm.horas) AS acum
    FROM hour_movements hm JOIN project_enrollments pe ON pe.id = hm.enrollment_id
    WHERE hm.fecha_horas <= DATE '2026-12-31' GROUP BY 1
)
SELECT pt.student_id, coalesce(h.acum, 0) AS acum
FROM participantes pt LEFT JOIN horas h ON h.student_id = pt.student_id;

CREATE TEMP VIEW r_conc AS
WITH rep AS (SELECT p.id, (p.atributos ->> 'alumnos_css')::int AS alumnos FROM projects p
             WHERE p.atributos ? 'alumnos_css' AND EXTRACT(YEAR FROM p.fecha_inicio) = 2026),
     ins AS (SELECT pe.project_id AS id, count(*) AS n FROM project_enrollments pe
             WHERE EXTRACT(YEAR FROM pe.asignada_en AT TIME ZONE 'America/El_Salvador')::int = 2026 GROUP BY 1)
SELECT rep.alumnos, coalesce(ins.n, 0) AS n
FROM rep FULL JOIN ins USING (id) JOIN projects p ON p.id = coalesce(rep.id, ins.id)
WHERE NOT (p.atributos ? 'sistema');

CREATE TEMP TABLE r_antes ON COMMIT DROP AS
SELECT (SELECT count(*) FROM projects) AS proyectos,
       (SELECT count(*) FROM project_enrollments) AS inscripciones,
       (SELECT count(*) FROM hour_movements) AS movimientos,
       (SELECT sum(horas) FROM hour_movements) AS horas,
       (SELECT count(*) FROM r_completaron) AS participantes_2026,
       (SELECT count(*) FROM r_completaron WHERE acum >= 600) AS completaron_600,
       (SELECT sum(n) FROM r_conc) AS insc_2026,
       (SELECT sum(alumnos) FROM r_conc) AS excel_2026;

\echo
\echo '=== A. Participaciones que se reinsertan en 524/33 (sin horas) ==='
SELECT s.carnet, r.estado, (r.asignada_en AT TIME ZONE 'America/El_Salvador')::date AS asignada,
       (r.cerrada_en AT TIME ZONE 'America/El_Salvador')::date AS cerrada,
       g.estado AS estado_en_34,
       (SELECT coalesce(sum(h.horas), 0) FROM hour_movements h WHERE h.enrollment_id = g.id) AS horas_en_34
FROM r_filas r
JOIN students s ON s.id = r.student_id
LEFT JOIN projects p33 ON p33.id = r.project_id
LEFT JOIN projects p34 ON p34.institution_id = p33.institution_id AND p34.correlativo_css = '34'
LEFT JOIN project_enrollments g ON g.project_id = p34.id AND g.student_id = r.student_id
ORDER BY horas_en_34 DESC, s.carnet;

DO $$
BEGIN
    IF (SELECT count(*) FROM r_filas) <> 19 THEN
        RAISE EXCEPTION 'Abortado: se esperaban 19 participaciones auditadas, hay %', (SELECT count(*) FROM r_filas);
    END IF;
    IF (SELECT count(DISTINCT project_id) FROM r_filas) <> 1
       OR EXISTS (SELECT 1 FROM project_enrollments e WHERE e.project_id = (SELECT min(project_id::text)::uuid FROM r_filas)) THEN
        RAISE EXCEPTION 'Abortado: el proyecto 33 ya tiene inscripciones o las filas no son de un único proyecto';
    END IF;
    IF EXISTS (SELECT 1 FROM project_enrollments e JOIN r_filas r ON e.id = r.id
                  OR (e.student_id = r.student_id AND e.project_id = r.project_id)) THEN
        RAISE EXCEPTION 'Abortado: alguna participación ya existe';
    END IF;
    IF EXISTS (SELECT 1 FROM r_filas r
               JOIN projects p33 ON p33.id = r.project_id
               WHERE NOT EXISTS (SELECT 1 FROM project_enrollments g JOIN projects p34 ON p34.id = g.project_id
                                 WHERE g.student_id = r.student_id AND p34.institution_id = p33.institution_id
                                   AND p34.correlativo_css = '34')) THEN
        RAISE EXCEPTION 'Abortado: algún estudiante ya no está inscrito en el 34';
    END IF;
END $$;

-- ── Reinserción (sin movimientos de horas) ─────────────────────────────────
INSERT INTO project_enrollments (id, project_id, student_id, cargo, estado, asignada_en, cerrada_en, created_at, updated_at)
SELECT id, project_id, student_id, cargo, estado, asignada_en, cerrada_en, created_at, updated_at FROM r_filas;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM hour_movements h JOIN r_filas r ON r.id = h.enrollment_id) THEN
        RAISE EXCEPTION 'Abortado: las participaciones reinsertadas no deben tener horas';
    END IF;
END $$;

\echo
\echo '=== B. Totales antes / después ==='
SELECT 'proyectos' AS metrica, a.proyectos AS antes, (SELECT count(*) FROM projects) AS despues FROM r_antes a
UNION ALL SELECT 'participaciones', a.inscripciones, (SELECT count(*) FROM project_enrollments) FROM r_antes a
UNION ALL SELECT 'movimientos de horas', a.movimientos, (SELECT count(*) FROM hour_movements) FROM r_antes a
UNION ALL SELECT 'horas totales', a.horas, (SELECT sum(horas) FROM hour_movements) FROM r_antes a
UNION ALL SELECT 'participantes 2026', a.participantes_2026, (SELECT count(*) FROM r_completaron) FROM r_antes a
UNION ALL SELECT 'completaron 600 h (2026)', a.completaron_600, (SELECT count(*) FROM r_completaron WHERE acum >= 600) FROM r_antes a
UNION ALL SELECT 'inscripciones 2026 (conciliación)', a.insc_2026, (SELECT sum(n) FROM r_conc) FROM r_antes a
UNION ALL SELECT 'alumnos Excel CSS 2026', a.excel_2026, (SELECT sum(alumnos) FROM r_conc) FROM r_antes a;

\if :aplicar
  COMMIT;
  \echo
  \echo '>>> REINSERCIÓN APLICADA (COMMIT).'
\else
  ROLLBACK;
  \echo
  \echo '>>> VISTA PREVIA: ROLLBACK, la base no cambió. Para aplicar: -v aplicar=1'
\endif
