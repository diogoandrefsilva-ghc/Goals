-- =====================================================================
-- Goals — Migração: resultados automáticos (08/12/2026).
-- Correr no SQL Editor do Supabase, DEPOIS de
-- schema.sql -> functions.sql -> policies.sql, push-notificacoes.sql
-- (é esse que liga o pg_cron/pg_net e o secret `service_role_key` na Vault)
-- e sync-log.sql.
-- É IDEMPOTENTE: pode ser corrida mais que uma vez sem erro.
--
-- ORDEM DE DEPLOY: as duas Edge Functions PRIMEIRO
--   supabase functions deploy push-notificar-goals
--   supabase functions deploy calendario-sporting
-- e só depois este ficheiro. Com a função antiga, o pg_cron chamava-a com a
-- service role, ela tratava-a como um pedido do browser e recusava (403) —
-- nada se estragava, mas também nada se lançava.
--
-- O QUE FAZ:
-- o resultado de cada jogo passa a entrar sozinho, lido do mesmo calendário
-- do FotMob que os "Jogos confirmados" já usam (o marcador vem no título de
-- cada jogo). Grava `resultado` + `golos` SEM confirmação — decisão do dono,
-- assumindo que o FotMob é fiável e que, à hora a que se lê, o jogo já
-- acabou — e manda o mesmo aviso "⚽ Resultado fechado", com a dívida de
-- cada amigo, que o modal de editar manda.
--
-- QUANDO (`goals.resultado_atraso_min`), contado do início do jogo:
--   · 2h10 — jogos que acabam aos 90': Liga Portugal, fase de liga da
--     Champions ("J1"…"J8") e primeiras mãos ("1.ª mão", "1.ª m", "ida");
--   · 3h   — tudo o resto, que pode ir a prolongamento e penáltis (Taças,
--     segundas mãos, finais, Supertaça). Na dúvida, 3h: um resultado meia
--     hora mais tarde não custa nada, um resultado a meio custa dinheiro.
--     (Nota: as meias-finais da Taça de Portugal são a duas mãos mas a
--     jornada não o diz — ficam com 3h também na 1.ª mão.)
--   A Edge Function confirma outra vez com a hora do FOTMOB, para um jogo que
--   mudou de hora e ainda tem a antiga gravada aqui não ser lido a meio.
--   Sem `hora` gravada conta-se a partir das 23:59 desse dia.
--
-- QUANTAS VEZES: o pg_cron corre de 5 em 5 min, mas só chama a Edge Function
-- quando há um jogo "devido" (o resto do tempo é uma consulta à BD e mais
-- nada). Por jogo: a 1.ª leitura à hora certa; se o FotMob ainda não tiver o
-- marcador, mais 5 de 30 em 30 min; depois de 6 em 6 horas (o intervalo que
-- o próprio feed pede); ao fim de 4 dias desiste, e fica para o admin. Um
-- jogo que a função marque `manual` (adversário diferente no FotMob, marcador
-- num formato desconhecido, já lançado à mão) não volta a ser tentado.
--
-- DIAGNÓSTICO: `goals.resultados_auto` (uma linha por jogo tentado) e o
-- `goals.sync_log` (`quem = 'automatico'`, `detalhe->>'passo' = 'resultados'`).
--   SELECT j.data, j.adversario, r.* FROM goals.resultados_auto r
--     JOIN goals.jogos j ON j.id = r.jogo_id ORDER BY r.ultima_tentativa DESC;
--
-- DESLIGAR: SELECT cron.unschedule('goals-resultados-auto');
-- =====================================================================

CREATE TABLE IF NOT EXISTS goals.resultados_auto (
  jogo_id            bigint      NOT NULL REFERENCES goals.jogos (id) ON DELETE CASCADE,
  tentativas         integer     NOT NULL DEFAULT 0,
  primeira_tentativa timestamptz NOT NULL DEFAULT now(),
  ultima_tentativa   timestamptz NOT NULL DEFAULT now(),
  -- 'a_tentar' | 'lancado' | 'manual' (já não se tenta: fica para o admin)
  estado             text        NOT NULL DEFAULT 'a_tentar',
  motivo             text,
  lancado_em         timestamptz,
  CONSTRAINT resultados_auto_pkey PRIMARY KEY (jogo_id),
  CONSTRAINT resultados_auto_estado_chk CHECK (estado IN ('a_tentar', 'lancado', 'manual'))
);

ALTER TABLE goals.resultados_auto ENABLE ROW LEVEL SECURITY;

-- Ler: só o admin (é diagnóstico). Escrever: só a service role (Edge
-- Function) e a função do pg_cron (SECURITY DEFINER) — nenhuma policy de
-- escrita, de propósito.
DROP POLICY IF EXISTS resultados_auto_sel ON goals.resultados_auto;
CREATE POLICY resultados_auto_sel ON goals.resultados_auto FOR SELECT
  USING (goals.is_admin());

-- Ver o comentário do GRANT em schema.sql: sem isto, a service role leva
-- "permission denied" em silêncio.
GRANT SELECT, INSERT, UPDATE, DELETE ON goals.resultados_auto TO service_role;

-- ---------------------------------------------------------------------
-- Quanto tempo depois do início se lê o resultado, em minutos.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION goals.resultado_atraso_min(p_competicao text, p_jornada text)
RETURNS integer
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN coalesce(p_competicao, '') = 'Liga Portugal' THEN 130
    -- fase de liga da Champions (e qualquer outra jornada "J3")
    WHEN coalesce(p_jornada, '') ~* '^\s*j\s*\d+\s*$' THEN 130
    -- primeira mão: "1.ª mão", "1.ª m" (a IA corta aos 24 caracteres), "1ª mão"
    WHEN coalesce(p_jornada, '') ~* '(^|[^0-9])1\s*\.?\s*[ªºa]?\s*m([ãa]o)?(\W|$)' THEN 130
    WHEN coalesce(p_jornada, '') ~* '\mida\M' THEN 130
    ELSE 180
  END
$$;

-- ---------------------------------------------------------------------
-- Os jogos que já deviam ter resultado e ainda não têm, com o atraso de cada.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION goals.resultados_auto_devidos()
RETURNS TABLE (id bigint, atraso_min integer)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = goals, pg_temp
AS $$
  SELECT j.id, goals.resultado_atraso_min(j.competicao, j.jornada)
  FROM goals.jogos j
  LEFT JOIN goals.resultados_auto r ON r.jogo_id = j.id
  CROSS JOIN LATERAL (
    SELECT ((j.data + CASE WHEN j.hora ~ '^([01]?\d|2[0-3]):[0-5]\d$' THEN j.hora::time ELSE time '23:59' END)
            AT TIME ZONE 'Europe/Lisbon') AS inicio
  ) k
  WHERE j.golos IS NULL
    AND coalesce(j.adversario, '') <> ''
    AND NOT coalesce(j.por_definir, false)
    AND NOT coalesce(j.potencial, false)
    AND now() >= k.inicio + make_interval(mins => goals.resultado_atraso_min(j.competicao, j.jornada))
    AND now() <  k.inicio + interval '4 days'
    AND coalesce(r.estado, 'a_tentar') = 'a_tentar'
    AND (r.jogo_id IS NULL
         OR now() >= r.ultima_tentativa
                     + CASE WHEN r.tentativas < 6 THEN interval '30 minutes' ELSE interval '6 hours' END)
  ORDER BY j.data, j.id
  LIMIT 20;
$$;

-- ---------------------------------------------------------------------
-- O que o pg_cron corre: se houver jogos devidos, conta a tentativa (ANTES
-- de chamar — se a chamada se perder, o espaçamento mantém-se na mesma) e
-- chama a Edge Function com a service role da Vault. Devolve quantos jogos
-- foram pedidos.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION goals.resultados_auto_disparar()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = goals, pg_temp
AS $$
DECLARE
  v_jogos jsonb;
  v_n     integer;
  v_key   text;
BEGIN
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'atraso_min', d.atraso_min)), '[]'::jsonb),
         count(*)
    INTO v_jogos, v_n
    FROM goals.resultados_auto_devidos() d;
  IF v_n = 0 THEN
    RETURN 0;
  END IF;

  SELECT decrypted_secret INTO v_key FROM vault.decrypted_secrets WHERE name = 'service_role_key';
  IF v_key IS NULL OR v_key = '' THEN
    RAISE WARNING 'goals.resultados_auto_disparar: falta o secret service_role_key na Vault (ver db/README.md)';
    RETURN 0;
  END IF;

  INSERT INTO goals.resultados_auto AS r (jogo_id, tentativas)
  SELECT (x->>'id')::bigint, 1 FROM jsonb_array_elements(v_jogos) x
  ON CONFLICT (jogo_id) DO UPDATE
    SET tentativas = r.tentativas + 1, ultima_tentativa = now();

  PERFORM net.http_post(
    url := 'https://gjweqwfbnkgnibhajldc.supabase.co/functions/v1/calendario-sporting',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || v_key
    ),
    body := jsonb_build_object('modo', 'resultados', 'jogos', v_jogos),
    timeout_milliseconds := 60000
  );
  RETURN v_n;
END;
$$;

-- Só o pg_cron (corre como postgres) — nunca pela API.
REVOKE ALL ON FUNCTION goals.resultados_auto_devidos() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION goals.resultados_auto_disparar() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------
-- De 5 em 5 minutos. Sem jogos devidos é só a consulta de cima.
-- ---------------------------------------------------------------------
SELECT cron.unschedule('goals-resultados-auto')
WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'goals-resultados-auto');

SELECT cron.schedule(
  'goals-resultados-auto',
  '*/5 * * * *',
  $$ SELECT goals.resultados_auto_disparar(); $$
);
