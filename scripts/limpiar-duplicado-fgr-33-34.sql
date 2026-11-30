-- =============================================================================
-- Limpieza del duplicado FISCALIA GENERAL DE LA REPUBLICA (código CSS 524),
-- proyectos "APOYO ADMINISTRATIVO Y JURIDICO" correlativos 33 y 34. Revisión 30/11/2026.
--
-- Contexto: `Derecho.pdf` (generado 20/11/2026) y `Ciencias juridicas.pdf` (generado
-- 25/11/2026) son dos versiones del MISMO reporte de horas de la carrera de Ciencias
-- Jurídicas. Entre una y otra el CSS reportó a los mismos estudiantes con otro
-- correlativo: 33 en la versión vieja y 34 en la nueva (que además trae horas
-- actualizadas y un estudiante más). La importación los inscribió en ambos proyectos
-- y sus horas se contaron dos veces.
--
-- Por qué NO es una fusión con alias (como scripts/fusionar-proyectos-pdf-grupo1.sql):
-- el Excel CSS («Memoria de Labores») lista 524/33 (5 alumnos) y 524/34 (20 alumnos)
-- como dos proyectos oficiales distintos. Borrar el 33 eliminaría un proyecto del
-- reporte, y un alias 524/33 → 34 haría que la fila 33 del Excel se resolviera al 34
-- en la próxima importación (le pisaría alumnos_css). Ambos proyectos se conservan.
--
-- Qué hace (en una sola transacción):
--   • Canónico: 524/34 (versión más reciente del PDF y del Excel). Duplicado: 524/33.
--   • Inscripciones duplicadas = las del 33 cuyo estudiante también está inscrito en el
--     34. Borra sus movimientos de horas y luego esas inscripciones. No toca el 34.
--   • El proyecto 33 queda sin inscripciones (sigue siendo proyecto oficial del Excel).
-- Controles (abortan sin cambiar nada): todas las inscripciones del 33 deben estar
-- repetidas en el 34; cada estudiante con horas en el 33 debe tener exactamente las
-- mismas horas en el 34; los conteos deben ser los diagnosticados (19 / 14 / 5524 h).
-- Todo queda en `auditoria` con actor 'script:limpieza-fgr-33-34' (reversible).
--
-- Uso:
--   Vista previa (por defecto, ROLLBACK):
--     psql -v ON_ERROR_STOP=1 -f scripts/limpiar-duplicado-fgr-33-34.sql
--   Aplicar (COMMIT):
--     psql -v ON_ERROR_STOP=1 -v aplicar=1 -f scripts/limpiar-duplicado-fgr-33-34.sql
-- =============================================================================

\set QUIET on
\pset pager off
\pset footer off
\if :{?aplicar}
\else
  \set aplicar 0
\endif

BEGIN;
SELECT set_config('app.actor', 'script:limpieza-fgr-33-34', true) \gset

CREATE TEMP TABLE l_proy ON COMMIT DROP AS
SELECT d.id AS dup_id, c.id AS can_id
FROM projects d
JOIN institutions i ON i.id = d.institution_id AND i.codigo_css = '524'
JOIN projects c ON c.institution_id = d.institution_id AND fn_import_numero(c.correlativo_css) = '34'
WHERE fn_import_numero(d.correlativo_css) = '33'
  AND d.nombre_clave = 'apoyo administrativo y juridico'
  AND c.nombre_clave = d.nombre_clave
  AND d.en_reporte_css AND c.en_reporte_css;

-- Inscripciones del 33 con su gemela del 34 y las horas de cada una.
CREATE TEMP TABLE l_dup ON COMMIT DROP AS
SELECT ed.id AS dup_enr, ec.id AS can_enr, ed.student_id, s.carnet,
       ed.estado AS estado_33, ec.estado AS estado_34,
       (SELECT coalesce(sum(h.horas), 0) FROM hour_movements h WHERE h.enrollment_id = ed.id)::int AS horas_33,
       (SELECT coalesce(sum(h.horas), 0) FROM hour_movements h WHERE h.enrollment_id = ec.id)::int AS horas_34
FROM l_proy p
JOIN project_enrollments ed ON ed.project_id = p.dup_id
JOIN students s ON s.id = ed.student_id
LEFT JOIN project_enrollments ec ON ec.project_id = p.can_id AND ec.student_id = ed.student_id;

-- Misma regla que la pantalla «Completaron 600 h» (dashboard.service.ts, completaron600)
-- para 2026: participantes del año y su acumulado hasta el 31/12/2026.
CREATE TEMP VIEW l_completaron AS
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

CREATE TEMP TABLE l_antes ON COMMIT DROP AS
SELECT (SELECT count(*) FROM projects) AS proyectos,
       (SELECT count(*) FROM project_enrollments) AS inscripciones,
       (SELECT count(*) FROM hour_movements) AS movimientos,
       (SELECT sum(horas) FROM hour_movements) AS horas,
       (SELECT count(*) FROM l_completaron) AS participantes_2026,
       (SELECT count(*) FROM l_completaron WHERE acum >= 600) AS completaron_600;

CREATE TEMP TABLE l_acum_antes ON COMMIT DROP AS
SELECT d.carnet, c.acum FROM l_dup d JOIN l_completaron c ON c.student_id = d.student_id;

\echo
\echo '=== A. Proyectos: duplicado (se vacía) y canónico (se conserva) ==='
SELECT CASE WHEN p.id = l.dup_id THEN 'DUPLICADO (se vacía)' ELSE 'CANÓNICO (queda)' END AS rol,
       i.codigo_css || '/' || p.correlativo_css AS proyecto, left(i.nombre, 34) AS institucion, p.titulo,
       p.estado, p.fecha_inicio, p.fecha_cierre, p.atributos ->> 'alumnos_css' AS alumnos_excel,
       (SELECT count(*) FROM project_enrollments e WHERE e.project_id = p.id) AS inscritos_hoy
FROM l_proy l JOIN projects p ON p.id IN (l.dup_id, l.can_id) JOIN institutions i ON i.id = p.institution_id
ORDER BY p.correlativo_css;

\echo
\echo '=== B. Inscripciones duplicadas del 33 (se borran) frente a su gemela del 34 (queda) ==='
SELECT carnet, estado_33, horas_33, estado_34, horas_34,
       CASE WHEN horas_33 > 0 THEN 'horas duplicadas' ELSE 'inscripción sin horas' END AS caso
FROM l_dup ORDER BY horas_33 DESC, carnet;

\echo
\echo '=== C. Movimientos de horas que se borran ==='
SELECT d.carnet, h.horas, h.fecha_horas, h.descripcion
FROM l_dup d JOIN hour_movements h ON h.enrollment_id = d.dup_enr ORDER BY h.horas DESC, d.carnet;

-- Controles previos.
DO $$
BEGIN
    IF (SELECT count(*) FROM l_proy) <> 1 THEN
        RAISE EXCEPTION 'Abortado: no se identificó un único par 524/33 – 524/34';
    END IF;
    IF EXISTS (SELECT 1 FROM l_dup WHERE can_enr IS NULL) THEN
        RAISE EXCEPTION 'Abortado: hay inscripciones del 33 sin gemela en el 34';
    END IF;
    IF EXISTS (SELECT 1 FROM l_dup WHERE horas_33 > 0 AND horas_33 <> horas_34) THEN
        RAISE EXCEPTION 'Abortado: un estudiante tiene horas distintas en el 33 y en el 34';
    END IF;
    IF (SELECT count(*) FROM l_dup) <> 19
       OR (SELECT count(*) FROM hour_movements h JOIN l_dup d ON d.dup_enr = h.enrollment_id) <> 14
       OR (SELECT sum(h.horas) FROM hour_movements h JOIN l_dup d ON d.dup_enr = h.enrollment_id) <> 5524 THEN
        RAISE EXCEPTION 'Abortado: los conteos no son los diagnosticados (19 inscripciones / 14 movimientos / 5524 h)';
    END IF;
END $$;

-- ── Limpieza ────────────────────────────────────────────────────────────────
DELETE FROM hour_movements h USING l_dup d WHERE h.enrollment_id = d.dup_enr;
DELETE FROM project_enrollments e USING l_dup d WHERE e.id = d.dup_enr;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM project_enrollments e JOIN l_proy p ON e.project_id = p.dup_id) THEN
        RAISE EXCEPTION 'Abortado: el proyecto 33 no quedó sin inscripciones';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM projects p JOIN l_proy l ON p.id = l.dup_id) THEN
        RAISE EXCEPTION 'Abortado: el proyecto 33 no debe borrarse';
    END IF;
END $$;

\echo
\echo '=== D. Totales antes / después ==='
SELECT 'proyectos' AS metrica, a.proyectos AS antes, (SELECT count(*) FROM projects) AS despues FROM l_antes a
UNION ALL SELECT 'participaciones', a.inscripciones, (SELECT count(*) FROM project_enrollments) FROM l_antes a
UNION ALL SELECT 'movimientos de horas', a.movimientos, (SELECT count(*) FROM hour_movements) FROM l_antes a
UNION ALL SELECT 'horas totales', a.horas, (SELECT sum(horas) FROM hour_movements) FROM l_antes a
UNION ALL SELECT 'participantes 2026', a.participantes_2026, (SELECT count(*) FROM l_completaron) FROM l_antes a
UNION ALL SELECT 'completaron 600 h (2026)', a.completaron_600, (SELECT count(*) FROM l_completaron WHERE acum >= 600) FROM l_antes a;

\echo
\echo '=== E. Horas acumuladas de los estudiantes afectados (pantalla 600 h) ==='
SELECT b.carnet, b.acum AS antes, c.acum AS despues, c.acum >= 600 AS completa_600
FROM l_acum_antes b
JOIN students s ON s.carnet = b.carnet
JOIN l_completaron c ON c.student_id = s.id
WHERE b.acum <> c.acum
ORDER BY b.acum DESC, b.carnet;

\if :aplicar
  COMMIT;
  \echo
  \echo '>>> LIMPIEZA APLICADA (COMMIT).'
\else
  ROLLBACK;
  \echo
  \echo '>>> VISTA PREVIA: ROLLBACK, la base no cambió. Para aplicar: -v aplicar=1'
\endif
