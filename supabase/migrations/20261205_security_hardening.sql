-- Security Hardening Migration (2026-12-05)
-- 1. Move Evolution API secrets & privileged operations out of the frontend into Postgres SECURITY DEFINER + pg_net.
-- 2. Wipe legacy plaintext password columns (profissional.senha_acesso, cliente.senha_canal).
-- 3. Enforce strict Row Level Security (RLS) across all sensitive tables and storage buckets.
-- NOTE: private.app_secrets values must be seeded out-of-band (never commit secrets in SQL).

-- ============================================================================
-- 1. PRIVATE SCHEMA & INTERNAL TABLES (ZERO ACCESS FROM PUBLIC / ANON / AUTH)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS private.app_secrets (
  key text PRIMARY KEY,
  value text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS private.evo_proxy_requests (
  request_id bigint PRIMARY KEY,
  user_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS private.password_reset_rate_limit (
  id bigserial PRIMARY KEY,
  identifier text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_pwd_reset_rl_ident_time
  ON private.password_reset_rate_limit (identifier, created_at DESC);

CREATE TABLE IF NOT EXISTS private.pending_password_resets (
  token uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  auth_user_id uuid,
  email text NOT NULL,
  display_name text NOT NULL,
  phone_e164 text NOT NULL,
  phone_masked text NOT NULL,
  temp_password text,
  check_req_id bigint,
  send_req_id bigint,
  step text NOT NULL DEFAULT 'checking',
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '2 minutes')
);

REVOKE ALL ON ALL TABLES IN SCHEMA private FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- 2. WIPE LEGACY PLAINTEXT PASSWORDS IN PUBLIC TABLES
-- ============================================================================
ALTER TABLE public.profissional ALTER COLUMN senha_acesso DROP NOT NULL;
UPDATE public.profissional SET senha_acesso = NULL WHERE senha_acesso IS NOT NULL;
UPDATE public.cliente SET senha_canal = NULL WHERE senha_canal IS NOT NULL;

-- ============================================================================
-- 3. ADMIN HELPER & PRIVATE WHATSAPP HELPERS
-- ============================================================================
CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = auth.uid() AND p.role IN ('admin', 'superadmin')
  )
  OR EXISTS (
    SELECT 1 FROM public.profissional pr
    WHERE pr.ativo = true
      AND pr.tem_acesso_admin = true
      AND lower(pr.email) = lower(coalesce(auth.jwt()->>'email', ''))
  );
$$;

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_admin() TO anon, authenticated;

CREATE OR REPLACE FUNCTION private.normalize_whatsapp_digits(p_raw text)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_digits text;
  v_ddd text;
  v_local text;
BEGIN
  v_digits := regexp_replace(coalesce(p_raw, ''), '\D', '', 'g');
  IF v_digits = '' OR length(v_digits) < 10 OR length(v_digits) > 15 THEN
    RETURN jsonb_build_object('valid', false, 'error', 'Telefone inválido.');
  END IF;

  IF v_digits ~ '^(.)\1+$' THEN
    RETURN jsonb_build_object('valid', false, 'error', 'Telefone inválido.');
  END IF;

  IF length(v_digits) IN (10, 11) THEN
    v_ddd := left(v_digits, 2);
    v_local := substring(v_digits from 3);
    IF v_ddd ~ '^[01]' THEN
      RETURN jsonb_build_object('valid', false, 'error', 'DDD inválido.');
    END IF;
    IF length(v_local) = 9 AND left(v_local, 1) IN ('6', '7', '8', '0') THEN
      RETURN jsonb_build_object('valid', false, 'error', 'Número de celular inválido.');
    END IF;
    IF v_local ~ '^(.)\1+$' THEN
      RETURN jsonb_build_object('valid', false, 'error', 'Telefone inválido.');
    END IF;
    RETURN jsonb_build_object('valid', true, 'number', '55' || v_digits, 'is_brazil', true);
  END IF;

  IF left(v_digits, 2) = '55' AND length(v_digits) IN (12, 13) THEN
    v_ddd := substring(v_digits from 3 for 2);
    v_local := substring(v_digits from 5);
    IF v_ddd ~ '^[01]' OR v_local ~ '^(.)\1+$' THEN
      RETURN jsonb_build_object('valid', false, 'error', 'Telefone inválido.');
    END IF;
    RETURN jsonb_build_object('valid', true, 'number', v_digits, 'is_brazil', true);
  END IF;

  RETURN jsonb_build_object('valid', true, 'number', v_digits, 'is_brazil', false);
END;
$$;

CREATE OR REPLACE FUNCTION private.mask_phone_for_display(p_digits text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_clean text;
BEGIN
  v_clean := regexp_replace(coalesce(p_digits, ''), '\D', '', 'g');
  IF length(v_clean) < 4 THEN
    RETURN '••••';
  END IF;
  RETURN '••••-' || right(v_clean, 4);
END;
$$;

CREATE OR REPLACE FUNCTION private.queue_whatsapp_text(
  p_phone_raw text,
  p_text text,
  p_log_meta jsonb DEFAULT '{}'::jsonb
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_url text;
  v_key text;
  v_inst text;
  v_modo text;
  v_teste_phone text;
  v_norm jsonb;
  v_target text;
  v_req_id bigint;
BEGIN
  SELECT value INTO v_url FROM private.app_secrets WHERE key = 'evolution_api_url';
  SELECT value INTO v_key FROM private.app_secrets WHERE key = 'evolution_api_key';
  SELECT value INTO v_inst FROM private.app_secrets WHERE key = 'evolution_instance';

  IF coalesce(v_url, '') = '' OR coalesce(v_key, '') = '' OR coalesce(v_inst, '') = '' THEN
    RETURN NULL;
  END IF;

  SELECT valor INTO v_modo FROM public.configuracao WHERE chave = 'whatsapp_modo_operacao' LIMIT 1;
  IF coalesce(v_modo, 'oficial') = 'desativado' THEN
    RETURN NULL;
  END IF;

  IF v_modo = 'teste' THEN
    SELECT valor INTO v_teste_phone FROM public.configuracao WHERE chave = 'whatsapp_numero_teste_luan' LIMIT 1;
    v_norm := private.normalize_whatsapp_digits(coalesce(v_teste_phone, '5531973651924'));
  ELSE
    v_norm := private.normalize_whatsapp_digits(p_phone_raw);
  END IF;

  IF coalesce((v_norm->>'valid')::boolean, false) = false THEN
    RETURN NULL;
  END IF;
  v_target := v_norm->>'number';

  SELECT net.http_post(
    url := rtrim(v_url, '/') || '/message/sendText/' || v_inst,
    headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', v_key),
    body := jsonb_build_object('number', v_target, 'text', p_text)
  ) INTO v_req_id;

  INSERT INTO public.conversa_whatsapp (telefone_cliente, role, mensagem, dados_extraidos)
  VALUES (
    v_target,
    'assistant',
    p_text,
    coalesce(p_log_meta, '{}'::jsonb) || jsonb_build_object('status', 'enviado', 'modo_operacao', coalesce(v_modo, 'oficial'))
  );

  RETURN v_req_id;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION private.normalize_whatsapp_digits(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.mask_phone_for_display(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.queue_whatsapp_text(text, text, jsonb) FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- 4. ADMIN EVOLUTION API PROXY RPCs (REMOVES VITE_EVOLUTION_API_KEY FROM CLIENT)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.evo_queue_request(
  p_method text,
  p_path text,
  p_body jsonb DEFAULT NULL
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_method text;
  v_path text;
  v_url text;
  v_key text;
  v_full_url text;
  v_headers jsonb;
  v_req_id bigint;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Acesso negado: apenas administradores podem acessar a API WhatsApp.'
      USING ERRCODE = '42501';
  END IF;

  v_method := upper(trim(coalesce(p_method, 'GET')));
  IF v_method NOT IN ('GET', 'POST', 'DELETE') THEN
    RAISE EXCEPTION 'Método HTTP inválido: %', v_method USING ERRCODE = '22023';
  END IF;

  v_path := trim(coalesce(p_path, ''));
  IF v_path = '' OR left(v_path, 1) <> '/'
     OR position('..' IN v_path) > 0
     OR position('://' IN v_path) > 0
     OR position('\' IN v_path) > 0
     OR v_path ~ E'[\r\n]' THEN
    RAISE EXCEPTION 'Caminho Evolution API inválido.' USING ERRCODE = '22023';
  END IF;

  IF NOT (
    v_path LIKE '/instance/connectionState/%'
    OR v_path LIKE '/instance/fetchInstances%'
    OR v_path LIKE '/instance/connect/%'
    OR v_path LIKE '/instance/logout/%'
    OR v_path LIKE '/instance/restart/%'
    OR v_path LIKE '/chat/findContacts/%'
    OR v_path LIKE '/chat/whatsappNumbers/%'
    OR v_path LIKE '/chat/sendPresence/%'
    OR v_path LIKE '/message/sendText/%'
    OR v_path LIKE '/message/sendMedia/%'
  ) THEN
    RAISE EXCEPTION 'Endpoint Evolution API não permitido: %', v_path USING ERRCODE = '42501';
  END IF;

  SELECT value INTO v_url FROM private.app_secrets WHERE key = 'evolution_api_url';
  SELECT value INTO v_key FROM private.app_secrets WHERE key = 'evolution_api_key';
  IF coalesce(v_url, '') = '' OR coalesce(v_key, '') = '' THEN
    RAISE EXCEPTION 'Segredos da Evolution API não configurados no servidor.' USING ERRCODE = 'P0002';
  END IF;

  v_full_url := rtrim(v_url, '/') || v_path;
  v_headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', v_key);

  IF v_method = 'GET' THEN
    SELECT net.http_get(url := v_full_url, headers := v_headers) INTO v_req_id;
  ELSIF v_method = 'POST' THEN
    SELECT net.http_post(url := v_full_url, headers := v_headers, body := coalesce(p_body, '{}'::jsonb)) INTO v_req_id;
  ELSIF v_method = 'DELETE' THEN
    SELECT net.http_delete(url := v_full_url, headers := v_headers) INTO v_req_id;
  END IF;

  DELETE FROM private.evo_proxy_requests WHERE created_at < now() - interval '1 hour';
  INSERT INTO private.evo_proxy_requests (request_id, user_id) VALUES (v_req_id, auth.uid())
  ON CONFLICT (request_id) DO UPDATE SET user_id = EXCLUDED.user_id, created_at = now();

  RETURN v_req_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.evo_poll_response(p_request_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_exists boolean;
  v_status integer;
  v_content text;
  v_err text;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Acesso negado.' USING ERRCODE = '42501';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM private.evo_proxy_requests
    WHERE request_id = p_request_id AND user_id = auth.uid()
  ) INTO v_exists;

  IF NOT v_exists THEN
    RAISE EXCEPTION 'Requisição não encontrada para este usuário.' USING ERRCODE = '42501';
  END IF;

  SELECT r.status_code, r.content, r.error_msg
    INTO v_status, v_content, v_err
  FROM net._http_response r
  WHERE r.id = p_request_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('done', false);
  END IF;

  RETURN jsonb_build_object(
    'done', true,
    'status_code', v_status,
    'content', v_content,
    'error_msg', v_err
  );
END;
$$;

REVOKE ALL ON FUNCTION public.evo_queue_request(text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.evo_queue_request(text, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.evo_poll_response(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.evo_poll_response(bigint) TO authenticated;

-- ============================================================================
-- 5. TEMPORARY PASSWORD RECOVERY RPCs (RATE-LIMITED, FAIL-CLOSED, SERVER-SIDE)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.solicitar_senha_temporaria_iniciar(p_identificador text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_ident text;
  v_rl_key text;
  v_recent_count integer;
  v_clean_email text;
  v_digits text;
  v_last8 text;
  v_auth_id uuid;
  v_email text;
  v_display_name text;
  v_raw_phone text;
  v_norm jsonb;
  v_phone_e164 text;
  v_candidates text[];
  v_local_part text;
  v_temp_pwd text;
  v_url text;
  v_key text;
  v_inst text;
  v_check_req_id bigint;
  v_token uuid;
BEGIN
  v_ident := trim(coalesce(p_identificador, ''));
  IF v_ident = '' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Informe seu e-mail ou WhatsApp cadastrado.');
  END IF;

  -- Cleanup expired resets & old rate limit entries
  DELETE FROM private.pending_password_resets WHERE expires_at < now();
  DELETE FROM private.password_reset_rate_limit WHERE created_at < now() - interval '1 hour';

  IF position('@' IN v_ident) > 0 THEN
    v_rl_key := 'email:' || lower(v_ident);
  ELSE
    v_rl_key := 'phone:' || right(regexp_replace(v_ident, '\D', '', 'g'), 11);
  END IF;

  SELECT count(*) INTO v_recent_count
  FROM private.password_reset_rate_limit
  WHERE identifier = v_rl_key
    AND created_at > now() - interval '15 minutes';

  IF v_recent_count >= 3 THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Muitas solicitações seguidas. Aguarde 15 minutos antes de tentar novamente.'
    );
  END IF;

  INSERT INTO private.password_reset_rate_limit (identifier) VALUES (v_rl_key);

  IF position('@' IN v_ident) > 0 THEN
    v_clean_email := lower(v_ident);

    SELECT u.id, u.email,
           coalesce(u.raw_user_meta_data->>'full_name', ''),
           coalesce(u.raw_user_meta_data->>'phone', '')
      INTO v_auth_id, v_email, v_display_name, v_raw_phone
    FROM auth.users u
    WHERE lower(u.email) = v_clean_email
    LIMIT 1;

    IF coalesce(v_raw_phone, '') = '' THEN
      SELECT c.nome, c.telefone INTO v_display_name, v_raw_phone
      FROM public.cliente c
      WHERE lower(c.email) = v_clean_email
        AND coalesce(c.telefone, '') <> ''
      LIMIT 1;
    END IF;

    IF coalesce(v_raw_phone, '') = '' THEN
      SELECT p.nome, p.telefone INTO v_display_name, v_raw_phone
      FROM public.profissional p
      WHERE lower(p.email) = v_clean_email
        AND coalesce(p.telefone, '') <> ''
      LIMIT 1;
    END IF;

    v_email := coalesce(v_email, v_clean_email);
  ELSE
    v_digits := regexp_replace(v_ident, '\D', '', 'g');
    IF length(v_digits) < 8 THEN
      RETURN jsonb_build_object('success', false, 'error', 'Informe o DDD + número completo do seu WhatsApp.');
    END IF;
    v_last8 := right(v_digits, 8);

    SELECT c.nome, c.email, c.telefone
      INTO v_display_name, v_email, v_raw_phone
    FROM public.cliente c
    WHERE regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g') LIKE '%' || v_last8
    ORDER BY (coalesce(c.email, '') NOT LIKE '%@cliente.demattos') DESC, c.created_date DESC
    LIMIT 1;

    IF coalesce(v_email, '') = '' THEN
      SELECT p.nome, p.email, p.telefone
        INTO v_display_name, v_email, v_raw_phone
      FROM public.profissional p
      WHERE regexp_replace(coalesce(p.telefone, ''), '\D', '', 'g') LIKE '%' || v_last8
      LIMIT 1;
    END IF;

    IF coalesce(v_email, '') <> '' THEN
      SELECT u.id, u.email, coalesce(nullif(v_display_name, ''), u.raw_user_meta_data->>'full_name', '')
        INTO v_auth_id, v_email, v_display_name
      FROM auth.users u
      WHERE lower(u.email) = lower(v_email)
      LIMIT 1;
    ELSE
      SELECT u.id, u.email, coalesce(u.raw_user_meta_data->>'full_name', ''), coalesce(u.raw_user_meta_data->>'phone', '')
        INTO v_auth_id, v_email, v_display_name, v_raw_phone
      FROM auth.users u
      WHERE regexp_replace(coalesce(u.raw_user_meta_data->>'phone', ''), '\D', '', 'g') LIKE '%' || v_last8
      LIMIT 1;
    END IF;

    v_raw_phone := coalesce(nullif(v_raw_phone, ''), v_digits);
  END IF;

  IF v_auth_id IS NULL OR coalesce(v_email, '') = '' THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Não encontramos uma conta com os dados informados. Verifique o e-mail/WhatsApp ou faça seu primeiro cadastro.'
    );
  END IF;

  v_norm := private.normalize_whatsapp_digits(v_raw_phone);
  IF coalesce((v_norm->>'valid')::boolean, false) = false THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Sua conta não possui um número de WhatsApp válido cadastrado. Fale com a barbearia pelo (31) 97365-1924.'
    );
  END IF;
  v_phone_e164 := v_norm->>'number';

  -- Build BR 8/9-digit candidates for WhatsApp verification
  v_candidates := ARRAY[v_phone_e164];
  IF left(v_phone_e164, 2) = '55' THEN
    IF length(v_phone_e164) = 13 AND substring(v_phone_e164 from 5 for 1) = '9' THEN
      v_candidates := array_append(v_candidates, substring(v_phone_e164 from 1 for 4) || substring(v_phone_e164 from 6));
    ELSIF length(v_phone_e164) = 12 THEN
      v_candidates := array_append(v_candidates, substring(v_phone_e164 from 1 for 4) || '9' || substring(v_phone_e164 from 5));
    END IF;
  END IF;

  SELECT value INTO v_url FROM private.app_secrets WHERE key = 'evolution_api_url';
  SELECT value INTO v_key FROM private.app_secrets WHERE key = 'evolution_api_key';
  SELECT value INTO v_inst FROM private.app_secrets WHERE key = 'evolution_instance';

  IF coalesce(v_url, '') = '' OR coalesce(v_key, '') = '' OR coalesce(v_inst, '') = '' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Serviço de envio via WhatsApp não configurado.');
  END IF;

  v_temp_pwd := 'DM' || lpad(((get_byte(extensions.gen_random_bytes(1), 0)::bigint * 65536
    + get_byte(extensions.gen_random_bytes(1), 0)::bigint * 256
    + get_byte(extensions.gen_random_bytes(1), 0)::bigint) % 1000000)::text, 6, '0');

  SELECT net.http_post(
    url := rtrim(v_url, '/') || '/chat/whatsappNumbers/' || v_inst,
    headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', v_key),
    body := jsonb_build_object('numbers', to_jsonb(v_candidates))
  ) INTO v_check_req_id;

  INSERT INTO private.pending_password_resets (
    auth_user_id, email, display_name, phone_e164, phone_masked, temp_password, check_req_id, step
  )
  VALUES (
    v_auth_id,
    v_email,
    coalesce(nullif(trim(v_display_name), ''), 'Cliente'),
    v_phone_e164,
    private.mask_phone_for_display(v_phone_e164),
    v_temp_pwd,
    v_check_req_id,
    'checking'
  )
  RETURNING token INTO v_token;

  RETURN jsonb_build_object('success', true, 'token', v_token);
END;
$$;

CREATE OR REPLACE FUNCTION public.solicitar_senha_temporaria_status(p_token uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_row private.pending_password_resets%ROWTYPE;
  v_status integer;
  v_content text;
  v_err text;
  v_json jsonb;
  v_found_num text;
  v_elem jsonb;
  v_url text;
  v_key text;
  v_inst text;
  v_first_name text;
  v_msg text;
  v_msg_log text;
  v_send_req_id bigint;
BEGIN
  DELETE FROM private.pending_password_resets WHERE expires_at < now();

  SELECT * INTO v_row FROM private.pending_password_resets WHERE token = p_token;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('done', true, 'success', false, 'error', 'Solicitação expirada. Tente novamente.');
  END IF;

  IF v_row.step = 'checking' THEN
    SELECT r.status_code, r.content, r.error_msg
      INTO v_status, v_content, v_err
    FROM net._http_response r
    WHERE r.id = v_row.check_req_id;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('done', false);
    END IF;

    IF v_err IS NOT NULL OR v_status IS NULL OR v_status < 200 OR v_status >= 300
       OR coalesce(v_content, '') ~* '(Connection Closed|statusCode":\s*428|instance.+not.+open|not connected)' THEN
      DELETE FROM private.pending_password_resets WHERE token = p_token;
      RETURN jsonb_build_object(
        'done', true,
        'success', false,
        'error', 'O WhatsApp da barbearia está temporariamente desconectado. Fale com a recepção pelo (31) 97365-1924.'
      );
    END IF;

    BEGIN
      v_json := v_content::jsonb;
    EXCEPTION WHEN OTHERS THEN
      v_json := '[]'::jsonb;
    END;

    IF jsonb_typeof(v_json) = 'array' THEN
      FOR v_elem IN SELECT value FROM jsonb_array_elements(v_json)
      LOOP
        IF coalesce((v_elem->>'exists')::boolean, false) = true THEN
          v_found_num := regexp_replace(coalesce(v_elem->>'jid', v_elem->>'number', ''), '@.*$', '');
          v_found_num := regexp_replace(v_found_num, '\D', '', 'g');
          EXIT WHEN length(v_found_num) >= 10;
        END IF;
      END LOOP;
    END IF;

    IF coalesce(v_found_num, '') = '' THEN
      DELETE FROM private.pending_password_resets WHERE token = p_token;
      RETURN jsonb_build_object(
        'done', true,
        'success', false,
        'error', 'O telefone cadastrado na sua conta não possui WhatsApp ativo. Fale com a barbearia pelo (31) 97365-1924.'
      );
    END IF;

    -- Update password ONLY after confirming Evolution API is connected & number has active WhatsApp
    UPDATE auth.users
    SET encrypted_password = extensions.crypt(v_row.temp_password, extensions.gen_salt('bf', 10)),
        email_confirmed_at = coalesce(email_confirmed_at, now()),
        raw_user_meta_data = coalesce(raw_user_meta_data, '{}'::jsonb) || jsonb_build_object(
          'must_change_password', true,
          'temp_password_issued_at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
        ),
        updated_at = now()
    WHERE id = v_row.auth_user_id;

    v_first_name := split_part(trim(v_row.display_name), ' ', 1);
    v_msg := E'💈 *Barbearia DeMattos* — *Recuperação de Acesso*\n\n'
          || 'Olá, *' || v_first_name || E'*!\n\n'
          || E'Sua senha temporária para entrar no aplicativo é:\n'
          || '🔑 *' || v_row.temp_password || E'*\n\n'
          || '📧 *E-mail de acesso:* ' || v_row.email || E'\n\n'
          || E'📲 Acesse: https://demattos.lynxems.com.br/Login\n'
          || 'Assim que entrar com esta senha temporária, o aplicativo já solicitará que você digite sua nova senha pessoal.';
    v_msg_log := replace(v_msg, v_row.temp_password, '********');

    SELECT value INTO v_url FROM private.app_secrets WHERE key = 'evolution_api_url';
    SELECT value INTO v_key FROM private.app_secrets WHERE key = 'evolution_api_key';
    SELECT value INTO v_inst FROM private.app_secrets WHERE key = 'evolution_instance';

    SELECT net.http_post(
      url := rtrim(v_url, '/') || '/message/sendText/' || v_inst,
      headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', v_key),
      body := jsonb_build_object('number', v_found_num, 'text', v_msg)
    ) INTO v_send_req_id;

    INSERT INTO public.conversa_whatsapp (telefone_cliente, role, mensagem, dados_extraidos)
    VALUES (
      v_found_num,
      'assistant',
      v_msg_log,
      jsonb_build_object('tipo', 'recuperacao_senha', 'status', 'enviado', 'cliente_original', v_row.display_name)
    );

    UPDATE private.pending_password_resets
    SET step = 'sending',
        send_req_id = v_send_req_id,
        temp_password = NULL,
        phone_e164 = v_found_num,
        phone_masked = private.mask_phone_for_display(v_found_num)
    WHERE token = p_token;

    RETURN jsonb_build_object('done', false);
  END IF;

  IF v_row.step = 'sending' THEN
    SELECT r.status_code, r.content, r.error_msg
      INTO v_status, v_content, v_err
    FROM net._http_response r
    WHERE r.id = v_row.send_req_id;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('done', false);
    END IF;

    DELETE FROM private.pending_password_resets WHERE token = p_token;

    IF v_err IS NULL AND v_status BETWEEN 200 AND 299 THEN
      RETURN jsonb_build_object(
        'done', true,
        'success', true,
        'email', v_row.email,
        'maskedPhone', v_row.phone_masked
      );
    ELSE
      RETURN jsonb_build_object(
        'done', true,
        'success', false,
        'error', 'Não foi possível enviar a senha temporária no WhatsApp agora. Tente novamente em instantes.'
      );
    END IF;
  END IF;

  DELETE FROM private.pending_password_resets WHERE token = p_token;
  RETURN jsonb_build_object('done', true, 'success', false, 'error', 'Estado inválido.');
END;
$$;

REVOKE ALL ON FUNCTION public.solicitar_senha_temporaria_iniciar(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.solicitar_senha_temporaria_iniciar(text) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.solicitar_senha_temporaria_status(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.solicitar_senha_temporaria_status(uuid) TO anon, authenticated;

-- ============================================================================
-- 6. SAFE PUBLIC READ RPCs (ZERO PII / ZERO SENHA_ACESSO EXPOSURE)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_profissionais_publicos()
RETURNS TABLE (
  id text,
  nome text,
  foto_url text,
  historico_profissional text,
  servicos_ids text[],
  destaque_home boolean,
  ativo boolean
)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.id, p.nome, p.foto_url, p.historico_profissional, p.servicos_ids, p.destaque_home, p.ativo
  FROM public.profissional p
  WHERE p.ativo = true
  ORDER BY p.nome;
$$;

CREATE OR REPLACE FUNCTION public.get_home_stats_publico()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'agendamentos_realizados', (SELECT count(*)::bigint FROM public.agendamento WHERE status = 'realizado')
  );
$$;

CREATE OR REPLACE FUNCTION public.verificar_cliente_por_telefone_publico(p_telefone text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_digits text;
  v_last8 text;
  v_exists boolean := false;
BEGIN
  v_digits := regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g');
  IF length(v_digits) < 8 THEN
    RETURN jsonb_build_object('success', true, 'exists', false);
  END IF;
  v_last8 := right(v_digits, 8);

  SELECT EXISTS (
    SELECT 1 FROM public.cliente c
    WHERE regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g') LIKE '%' || v_last8
  ) INTO v_exists;

  RETURN jsonb_build_object('success', true, 'exists', v_exists);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_horarios_disponiveis_publico(
  p_profissional_id text,
  p_data date,
  p_is_admin boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_allow_admin boolean := false;
  v_dow integer;
  v_prof_nome text;
  v_prof_ativo boolean;
  v_cfg public.config_agenda_profissional%ROWTYPE;
  v_has_cfg boolean := false;
  v_dias integer[];
  v_ini_min integer;
  v_fim_min integer;
  v_intervalo integer;
  v_alm_ini integer := NULL;
  v_alm_fim integer := NULL;
  v_today_br date;
  v_now_min_br integer;
  v_eh_hoje boolean;
  v_slot_min integer;
  v_slot_str text;
  v_slots_array text[];
  v_horarios jsonb := '[]'::jsonb;
  v_conflito boolean;
  v_bloqueado boolean;
BEGIN
  IF coalesce(p_profissional_id, '') = '' OR p_data IS NULL THEN
    RETURN jsonb_build_object('success', true, 'horarios', '[]'::jsonb);
  END IF;

  v_allow_admin := coalesce(p_is_admin, false) AND public.is_admin();
  v_dow := EXTRACT(DOW FROM p_data)::integer; -- 0=Dom, 1=Seg, ..., 6=Sab

  IF NOT v_allow_admin AND v_dow = 1 THEN
    RETURN jsonb_build_object('success', true, 'horarios', '[]'::jsonb);
  END IF;

  SELECT nome, ativo INTO v_prof_nome, v_prof_ativo
  FROM public.profissional
  WHERE id = p_profissional_id;

  IF NOT FOUND OR coalesce(v_prof_ativo, false) = false THEN
    RETURN jsonb_build_object('success', true, 'horarios', '[]'::jsonb);
  END IF;

  SELECT * INTO v_cfg
  FROM public.config_agenda_profissional
  WHERE profissional_id = p_profissional_id
  LIMIT 1;
  v_has_cfg := FOUND;

  IF v_has_cfg AND v_cfg.dias_semana IS NOT NULL THEN
    v_dias := v_cfg.dias_semana;
  ELSE
    v_dias := ARRAY[2, 3, 4, 5, 6];
  END IF;

  IF NOT (v_dow = ANY(v_dias)) THEN
    RETURN jsonb_build_object('success', true, 'horarios', '[]'::jsonb);
  END IF;

  v_ini_min := split_part(coalesce(v_cfg.horario_inicio, '09:00'), ':', 1)::integer * 60
             + split_part(coalesce(v_cfg.horario_inicio, '09:00'), ':', 2)::integer;
  v_fim_min := split_part(coalesce(v_cfg.horario_fim, '19:00'), ':', 1)::integer * 60
             + split_part(coalesce(v_cfg.horario_fim, '19:00'), ':', 2)::integer;
  v_intervalo := greatest(coalesce(v_cfg.intervalo_minutos, 60), 15);

  IF v_has_cfg THEN
    IF coalesce(v_cfg.horario_almoco_inicio, '') <> '' AND coalesce(v_cfg.horario_almoco_fim, '') <> '' THEN
      v_alm_ini := split_part(v_cfg.horario_almoco_inicio, ':', 1)::integer * 60
                 + split_part(v_cfg.horario_almoco_inicio, ':', 2)::integer;
      v_alm_fim := split_part(v_cfg.horario_almoco_fim, ':', 1)::integer * 60
                 + split_part(v_cfg.horario_almoco_fim, ':', 2)::integer;
    END IF;
  ELSE
    v_alm_ini := 12 * 60;
    v_alm_fim := 14 * 60;
  END IF;

  v_today_br := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_now_min_br := EXTRACT(HOUR FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer * 60
                + EXTRACT(MINUTE FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_eh_hoje := (p_data = v_today_br);

  WITH generated_slots AS (
    SELECT lpad((m / 60)::text, 2, '0') || ':' || lpad((m % 60)::text, 2, '0') AS slot
    FROM generate_series(v_ini_min, v_fim_min - 1, v_intervalo) AS m
    UNION
    SELECT hd.horario AS slot
    FROM public.horario_disponivel hd
    WHERE hd.profissional_id = p_profissional_id
      AND hd.data = p_data
      AND hd.disponivel = true
  )
  SELECT array_agg(slot ORDER BY slot) INTO v_slots_array FROM generated_slots;

  IF v_slots_array IS NULL THEN
    RETURN jsonb_build_object('success', true, 'horarios', '[]'::jsonb);
  END IF;

  FOREACH v_slot_str IN ARRAY v_slots_array
  LOOP
    v_slot_min := split_part(v_slot_str, ':', 1)::integer * 60 + split_part(v_slot_str, ':', 2)::integer;

    IF v_eh_hoje AND v_slot_min <= v_now_min_br + 15 THEN
      CONTINUE;
    END IF;

    IF v_alm_ini IS NOT NULL AND v_slot_min >= v_alm_ini AND v_slot_min < v_alm_fim THEN
      CONTINUE;
    END IF;

    SELECT EXISTS (
      SELECT 1 FROM public.horario_disponivel hd
      WHERE hd.profissional_id = p_profissional_id
        AND hd.data = p_data
        AND hd.horario = v_slot_str
        AND hd.disponivel = false
    ) INTO v_bloqueado;

    IF v_bloqueado THEN
      CONTINUE;
    END IF;

    SELECT EXISTS (
      SELECT 1 FROM public.agendamento a
      WHERE a.profissional_id = p_profissional_id
        AND a.data = p_data
        AND a.status IN ('pendente', 'confirmado')
        AND v_slot_min >= (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer)
        AND v_slot_min < coalesce(
          CASE WHEN coalesce(a.horario_fim, '') <> '' THEN
            split_part(a.horario_fim, ':', 1)::integer * 60 + split_part(a.horario_fim, ':', 2)::integer
          ELSE NULL END,
          (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer + coalesce(a.duracao_total, 30))
        )
    ) INTO v_conflito;

    IF NOT v_conflito THEN
      v_horarios := v_horarios || jsonb_build_array(
        jsonb_build_object(
          'profissional_id', p_profissional_id,
          'profissional_nome', v_prof_nome,
          'data', p_data::text,
          'horario', v_slot_str,
          'disponivel', true
        )
      );
    END IF;
  END LOOP;

  RETURN jsonb_build_object('success', true, 'horarios', v_horarios);
END;
$$;

REVOKE ALL ON FUNCTION public.get_profissionais_publicos() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_profissionais_publicos() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_home_stats_publico() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_home_stats_publico() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.verificar_cliente_por_telefone_publico(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.verificar_cliente_por_telefone_publico(text) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_horarios_disponiveis_publico(text, date, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_horarios_disponiveis_publico(text, date, boolean) TO anon, authenticated;

-- ============================================================================
-- 7. PUBLIC & AUTHENTICATED TRANSACTIONAL RPCs
-- ============================================================================
CREATE OR REPLACE FUNCTION public.criar_agendamento_publico_rpc(p_form_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_name text;
  v_phone_raw text;
  v_phone text;
  v_email_informado text;
  v_email_fallback text;
  v_prof_id text;
  v_data_str text;
  v_data date;
  v_horario text;
  v_message text;
  v_criado_por_admin boolean;
  v_servicos_ids text[];
  v_dow integer;
  v_dias integer[];
  v_prof_nome text;
  v_prof_tel text;
  v_duracao integer;
  v_nomes_servicos text;
  v_ini_min integer;
  v_fim_min integer;
  v_horario_fim text;
  v_conflito boolean;
  v_conf_auto boolean := true;
  v_conf_val text;
  v_status_ag text;
  v_sufixo8 text;
  v_veio_wa boolean;
  v_cliente_id text;
  v_cli_cadastrado_wa boolean;
  v_ag public.agendamento%ROWTYPE;
  v_slot_id text;
  v_endereco text;
  v_conf_wa_ativo text;
  v_barbeiro_wa_ativo text;
  v_saudacao text;
  v_hora_br integer;
  v_data_br text;
  v_msg_cliente text;
  v_msg_barbeiro text;
BEGIN
  IF p_form_data IS NULL THEN
    RETURN jsonb_build_object('error', 'Dados do formulário não fornecidos.');
  END IF;

  v_name := trim(coalesce(p_form_data->>'name', ''));
  v_phone_raw := coalesce(p_form_data->>'phone', '');
  v_phone := regexp_replace(v_phone_raw, '\D', '', 'g');
  v_email_informado := lower(trim(coalesce(p_form_data->>'email', '')));
  v_prof_id := trim(coalesce(p_form_data->>'profissional_id', ''));
  v_data_str := trim(coalesce(p_form_data->>'data', ''));
  v_horario := left(trim(coalesce(p_form_data->>'horario', '')), 5);
  v_message := coalesce(p_form_data->>'message', '');
  v_criado_por_admin := coalesce((p_form_data->>'criadoPorAdmin')::boolean, false) AND public.is_admin();

  IF v_name = '' OR v_phone = '' OR v_prof_id = '' OR v_data_str = '' OR v_horario = '' THEN
    RETURN jsonb_build_object('error', 'Por favor, preencha todos os campos obrigatórios.');
  END IF;

  IF length(v_phone) < 10 THEN
    RETURN jsonb_build_object('error', 'O telefone deve ter pelo menos 10 dígitos.');
  END IF;

  SELECT coalesce(array_agg(value), ARRAY[]::text[]) INTO v_servicos_ids
  FROM jsonb_array_elements_text(coalesce(p_form_data->'servicos_ids', '[]'::jsonb));

  IF array_length(v_servicos_ids, 1) IS NULL OR array_length(v_servicos_ids, 1) = 0 THEN
    RETURN jsonb_build_object('error', 'Por favor, selecione pelo menos um serviço.');
  END IF;

  BEGIN
    v_data := v_data_str::date;
  EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('error', 'Data de agendamento inválida.');
  END;

  v_dow := EXTRACT(DOW FROM v_data)::integer;
  IF NOT v_criado_por_admin THEN
    IF v_dow = 1 THEN
      RETURN jsonb_build_object('error', 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha outro dia (terça a sábado).');
    END IF;
    SELECT dias_semana INTO v_dias
    FROM public.config_agenda_profissional
    WHERE profissional_id = v_prof_id
    LIMIT 1;
    IF v_dias IS NOT NULL AND NOT (v_dow = ANY(v_dias)) THEN
      RETURN jsonb_build_object('error', 'O profissional não atende neste dia da semana. Por favor, escolha outra data.');
    END IF;
  END IF;

  SELECT nome, telefone INTO v_prof_nome, v_prof_tel
  FROM public.profissional
  WHERE id = v_prof_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Profissional não encontrado.');
  END IF;

  SELECT
    coalesce(sum(coalesce(duracao, 30)), 30)::integer,
    coalesce(string_agg(nome, ', '), 'Serviço Barbearia')
  INTO v_duracao, v_nomes_servicos
  FROM public.servico
  WHERE id = ANY(v_servicos_ids);

  v_duracao := coalesce(v_duracao, 30);
  v_ini_min := split_part(v_horario, ':', 1)::integer * 60 + split_part(v_horario, ':', 2)::integer;
  v_fim_min := v_ini_min + v_duracao;
  v_horario_fim := lpad((v_fim_min / 60)::text, 2, '0') || ':' || lpad((v_fim_min % 60)::text, 2, '0');

  -- Preserva regra: bloqueia apenas se o início escolhido estiver ocupado por outro agendamento
  SELECT EXISTS (
    SELECT 1 FROM public.agendamento a
    WHERE a.profissional_id = v_prof_id
      AND a.data = v_data
      AND a.status IN ('pendente', 'confirmado')
      AND v_ini_min >= (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer)
      AND v_ini_min < coalesce(
        CASE WHEN coalesce(a.horario_fim, '') <> '' THEN
          split_part(a.horario_fim, ':', 1)::integer * 60 + split_part(a.horario_fim, ':', 2)::integer
        ELSE NULL END,
        (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer + coalesce(a.duracao_total, 30))
      )
  ) INTO v_conflito;

  IF v_conflito THEN
    RETURN jsonb_build_object('error', 'O profissional ' || v_prof_nome || ' já possui agendamento neste horário. Por favor, escolha outro horário.');
  END IF;

  SELECT valor INTO v_conf_val FROM public.configuracao WHERE chave = 'confirmacao_automatica_agendamento' LIMIT 1;
  IF v_conf_val IS NOT NULL THEN
    v_conf_auto := (v_conf_val = 'true');
  END IF;
  v_status_ag := CASE WHEN v_conf_auto THEN 'confirmado' ELSE 'pendente' END;

  -- Upsert seguro de cliente (nunca grava senha_canal em texto puro nem altera créditos)
  v_email_fallback := coalesce(nullif(v_email_informado, ''), v_phone || '@cliente.demattos');
  v_sufixo8 := right(v_phone, 8);
  v_veio_wa := coalesce((p_form_data->>'veioViaWhatsApp')::boolean, false);

  IF NOT v_veio_wa AND length(v_sufixo8) >= 8 THEN
    SELECT EXISTS (
      SELECT 1 FROM public.conversa_whatsapp cw
      WHERE regexp_replace(coalesce(cw.telefone_cliente, ''), '\D', '', 'g') LIKE '%' || v_sufixo8
        AND (cw.dados_extraidos IS NULL OR cw.dados_extraidos->>'status' IS NULL OR cw.dados_extraidos->>'status' = 'enviado')
    ) INTO v_veio_wa;
  END IF;

  SELECT id, cadastrado_via_whatsapp INTO v_cliente_id, v_cli_cadastrado_wa
  FROM public.cliente c
  WHERE regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g') = v_phone
     OR regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g') LIKE '%' || v_sufixo8
     OR (v_email_informado <> '' AND lower(c.email) = v_email_informado)
  LIMIT 1;

  IF v_cliente_id IS NOT NULL THEN
    UPDATE public.cliente
    SET nome = v_name,
        email = CASE WHEN v_email_informado <> '' THEN v_email_informado ELSE email END,
        cadastrado_via_whatsapp = CASE WHEN v_veio_wa AND coalesce(cadastrado_via_whatsapp, false) = false THEN true ELSE cadastrado_via_whatsapp END
    WHERE id = v_cliente_id;
  ELSE
    INSERT INTO public.cliente (nome, telefone, email, observacoes, tem_canal, senha_canal, ai_credits, cadastrado_via_whatsapp)
    VALUES (
      v_name,
      v_phone,
      v_email_fallback,
      v_message,
      coalesce(nullif(p_form_data->>'senhaCanal', '') IS NOT NULL, false),
      NULL,
      0,
      v_veio_wa
    )
    RETURNING id INTO v_cliente_id;
  END IF;

  INSERT INTO public.agendamento (
    cliente_nome, cliente_telefone, profissional_id, profissional_nome,
    servico, data, horario, horario_fim, duracao_total, observacoes, status, confirmado_automaticamente
  )
  VALUES (
    v_name, v_phone, v_prof_id, v_prof_nome,
    v_nomes_servicos, v_data, v_horario, v_horario_fim, v_duracao, v_message, v_status_ag, v_conf_auto
  )
  RETURNING * INTO v_ag;

  SELECT id INTO v_slot_id
  FROM public.horario_disponivel
  WHERE profissional_id = v_prof_id AND data = v_data AND horario = v_horario
  LIMIT 1;

  IF v_slot_id IS NOT NULL THEN
    UPDATE public.horario_disponivel SET disponivel = false WHERE id = v_slot_id;
  ELSE
    INSERT INTO public.horario_disponivel (profissional_id, profissional_nome, data, horario, disponivel)
    VALUES (v_prof_id, v_prof_nome, v_data, v_horario, false);
  END IF;

  -- Enfileira notificações WhatsApp no servidor via pg_net
  v_hora_br := EXTRACT(HOUR FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_saudacao := CASE WHEN v_hora_br BETWEEN 5 AND 11 THEN 'Bom dia' WHEN v_hora_br BETWEEN 12 AND 17 THEN 'Boa tarde' ELSE 'Boa noite' END;
  v_data_br := to_char(v_data, 'DD/MM/YYYY');
  SELECT coalesce((SELECT valor FROM public.configuracao WHERE chave = 'endereco' LIMIT 1), 'Barbearia DeMattos') INTO v_endereco;
  SELECT coalesce((SELECT valor FROM public.configuracao WHERE chave = 'whatsapp_confirmacao_ativo' LIMIT 1), 'true') INTO v_conf_wa_ativo;
  SELECT coalesce((SELECT valor FROM public.configuracao WHERE chave = 'whatsapp_notificar_barbeiro_ativo' LIMIT 1), 'true') INTO v_barbeiro_wa_ativo;

  IF v_conf_auto AND v_conf_wa_ativo <> 'false' THEN
    v_msg_cliente := E'💈 *Barbearia DeMattos* 💈\n\n'
      || v_saudacao || ', *' || v_name || E'*! Seu horário está confirmado. ✅\n\n'
      || '✂️ *Profissional:* ' || v_prof_nome || E'\n'
      || '🛠️ *Serviço:* ' || v_nomes_servicos || E'\n'
      || '📅 *Data:* ' || v_data_br || E'\n'
      || '⏰ *Horário:* ' || v_horario || E'\n'
      || '📍 *Endereço:* ' || v_endereco || E'\n\n'
      || 'Te esperamos no horário marcado!';
    PERFORM private.queue_whatsapp_text(
      v_phone,
      v_msg_cliente,
      jsonb_build_object('tipo', 'confirmacao', 'agendamento_id', v_ag.id, 'cliente_original', v_name)
    );
  END IF;

  IF v_barbeiro_wa_ativo <> 'false' AND coalesce(v_prof_tel, '') <> '' THEN
    v_msg_barbeiro := E'💈 *Novo Agendamento Recebido!* 💈\n\n'
      || v_saudacao || ', *' || v_prof_nome || E'*! Novo horário:\n\n'
      || '👤 *Cliente:* ' || v_name || E'\n'
      || '📱 *Telefone:* ' || v_phone || E'\n'
      || '🛠️ *Serviço:* ' || v_nomes_servicos || E'\n'
      || '📅 *Data:* ' || v_data_br || E'\n'
      || '⏰ *Horário:* ' || v_horario || E'\n'
      || '💬 *Obs:* ' || coalesce(nullif(v_message, ''), 'Nenhuma');
    PERFORM private.queue_whatsapp_text(
      v_prof_tel,
      v_msg_barbeiro,
      jsonb_build_object('tipo', 'aviso_barbeiro_novo', 'agendamento_id', v_ag.id, 'cliente_original', v_prof_nome)
    );
  END IF;

  RETURN jsonb_build_object('success', true, 'agendamento', to_jsonb(v_ag), 'cliente_id', v_cliente_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.marcar_origem_whatsapp_rpc(p_telefone text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_email text;
  v_sufixo8 text;
  v_has_conv boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN false;
  END IF;
  v_email := lower(coalesce(auth.jwt()->>'email', ''));
  v_sufixo8 := right(regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g'), 8);
  IF v_email = '' OR length(v_sufixo8) < 8 THEN
    RETURN false;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.conversa_whatsapp cw
    WHERE regexp_replace(coalesce(cw.telefone_cliente, ''), '\D', '', 'g') LIKE '%' || v_sufixo8
      AND (cw.dados_extraidos IS NULL OR cw.dados_extraidos->>'status' IS NULL OR cw.dados_extraidos->>'status' = 'enviado')
  ) INTO v_has_conv;

  IF v_has_conv THEN
    UPDATE public.cliente
    SET cadastrado_via_whatsapp = true
    WHERE lower(email) = v_email;
  END IF;

  RETURN v_has_conv;
END;
$$;

CREATE OR REPLACE FUNCTION public.cancelar_meu_agendamento_rpc(p_agendamento_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_ag public.agendamento%ROWTYPE;
  v_is_owner boolean := false;
  v_cli_tel8 text;
  v_prof_tel text;
  v_saudacao text;
  v_hora_br integer;
  v_data_br text;
  v_cancel_wa text;
  v_barbeiro_wa text;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('error', 'Usuário não autenticado.');
  END IF;

  SELECT * INTO v_ag FROM public.agendamento WHERE id = p_agendamento_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Agendamento não encontrado.');
  END IF;

  IF public.is_admin() THEN
    v_is_owner := true;
  ELSE
    SELECT right(regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g'), 8) INTO v_cli_tel8
    FROM public.cliente c
    WHERE lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    LIMIT 1;

    IF v_cli_tel8 <> '' AND right(regexp_replace(coalesce(v_ag.cliente_telefone, ''), '\D', '', 'g'), 8) = v_cli_tel8 THEN
      v_is_owner := true;
    ELSIF EXISTS (
      SELECT 1 FROM public.profissional pr
      WHERE pr.id = v_ag.profissional_id
        AND pr.ativo = true
        AND lower(pr.email) = lower(coalesce(auth.jwt()->>'email', ''))
    ) THEN
      v_is_owner := true;
    END IF;
  END IF;

  IF NOT v_is_owner THEN
    RETURN jsonb_build_object('error', 'Você não tem permissão para cancelar este agendamento.');
  END IF;

  UPDATE public.horario_disponivel
  SET disponivel = true
  WHERE profissional_id = v_ag.profissional_id
    AND data = v_ag.data
    AND horario = v_ag.horario;

  UPDATE public.agendamento
  SET status = 'cancelado'
  WHERE id = p_agendamento_id
  RETURNING * INTO v_ag;

  SELECT telefone INTO v_prof_tel FROM public.profissional WHERE id = v_ag.profissional_id;
  v_hora_br := EXTRACT(HOUR FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_saudacao := CASE WHEN v_hora_br BETWEEN 5 AND 11 THEN 'Bom dia' WHEN v_hora_br BETWEEN 12 AND 17 THEN 'Boa tarde' ELSE 'Boa noite' END;
  v_data_br := to_char(v_ag.data, 'DD/MM/YYYY');
  SELECT coalesce((SELECT valor FROM public.configuracao WHERE chave = 'whatsapp_cancelamento_ativo' LIMIT 1), 'true') INTO v_cancel_wa;
  SELECT coalesce((SELECT valor FROM public.configuracao WHERE chave = 'whatsapp_notificar_barbeiro_ativo' LIMIT 1), 'true') INTO v_barbeiro_wa;

  IF v_cancel_wa <> 'false' THEN
    PERFORM private.queue_whatsapp_text(
      v_ag.cliente_telefone,
      E'💈 *Barbearia DeMattos* 💈\n\n' || v_saudacao || ', *' || v_ag.cliente_nome || E'*! Confirmamos o cancelamento do seu agendamento. ❌\n\n'
      || '✂️ *Profissional:* ' || coalesce(v_ag.profissional_nome, '') || E'\n'
      || '🛠️ *Serviço:* ' || v_ag.servico || E'\n'
      || '📅 *Data:* ' || v_data_br || ' às ' || v_ag.horario,
      jsonb_build_object('tipo', 'cancelamento', 'agendamento_id', v_ag.id, 'cliente_original', v_ag.cliente_nome)
    );
  END IF;

  IF v_barbeiro_wa <> 'false' AND coalesce(v_prof_tel, '') <> '' THEN
    PERFORM private.queue_whatsapp_text(
      v_prof_tel,
      E'💈 *Agendamento Cancelado* 💈\n\n' || v_saudacao || ', *' || coalesce(v_ag.profissional_nome, '') || E'*! O agendamento de *'
      || v_ag.cliente_nome || '* em ' || v_data_br || ' às ' || v_ag.horario || ' foi cancelado e o horário foi liberado.',
      jsonb_build_object('tipo', 'aviso_barbeiro_cancelamento', 'agendamento_id', v_ag.id, 'cliente_original', v_ag.profissional_nome)
    );
  END IF;

  RETURN jsonb_build_object('success', true, 'agendamento', to_jsonb(v_ag));
END;
$$;

CREATE OR REPLACE FUNCTION public.criar_agendamento_chat_rpc(
  p_profissional_nome text,
  p_servico_nome text,
  p_data date,
  p_horario text,
  p_observacoes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_email text;
  v_cli public.cliente%ROWTYPE;
  v_prof public.profissional%ROWTYPE;
  v_srv public.servico%ROWTYPE;
  v_dow integer;
  v_dur integer;
  v_ini_min integer;
  v_fim_min integer;
  v_horario_clean text;
  v_horario_fim text;
  v_ag public.agendamento%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('error', 'Faça login para agendar pelo assistente.');
  END IF;

  v_email := lower(coalesce(auth.jwt()->>'email', ''));
  SELECT * INTO v_cli FROM public.cliente WHERE lower(email) = v_email LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Cliente não encontrado.');
  END IF;

  IF p_data IS NULL OR coalesce(p_horario, '') = '' THEN
    RETURN jsonb_build_object('error', 'Data e horário são obrigatórios.');
  END IF;

  v_dow := EXTRACT(DOW FROM p_data)::integer;
  IF v_dow = 1 AND NOT public.is_admin() THEN
    RETURN jsonb_build_object('error', 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha outro dia (terça a sábado).');
  END IF;

  SELECT * INTO v_prof FROM public.profissional WHERE lower(nome) = lower(trim(p_profissional_nome)) AND ativo = true LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Profissional ' || coalesce(p_profissional_nome, '') || ' não encontrado.');
  END IF;

  SELECT * INTO v_srv FROM public.servico WHERE lower(nome) = lower(trim(p_servico_nome)) AND ativo = true LIMIT 1;
  v_dur := coalesce(v_srv.duracao, 30);
  v_horario_clean := left(trim(p_horario), 5);
  v_ini_min := split_part(v_horario_clean, ':', 1)::integer * 60 + split_part(v_horario_clean, ':', 2)::integer;
  v_fim_min := v_ini_min + v_dur;
  v_horario_fim := lpad((v_fim_min / 60)::text, 2, '0') || ':' || lpad((v_fim_min % 60)::text, 2, '0');

  INSERT INTO public.agendamento (
    cliente_nome, cliente_telefone, profissional_id, profissional_nome,
    servico, data, horario, horario_fim, duracao_total, observacoes, status, confirmado_automaticamente
  )
  VALUES (
    v_cli.nome, v_cli.telefone, v_prof.id, v_prof.nome,
    coalesce(v_srv.nome, p_servico_nome), p_data, v_horario_clean, v_horario_fim, v_dur,
    coalesce(nullif(p_observacoes, ''), 'Agendado via IA DeMattos'), 'confirmado', true
  )
  RETURNING * INTO v_ag;

  PERFORM private.queue_whatsapp_text(
    v_cli.telefone,
    E'💈 *Barbearia DeMattos* 💈\n\nOlá, *' || v_cli.nome || E'*! Seu horário via assistente está confirmado. ✅\n\n'
    || '✂️ *Profissional:* ' || v_prof.nome || E'\n'
    || '🛠️ *Serviço:* ' || v_ag.servico || E'\n'
    || '📅 *Data:* ' || to_char(p_data, 'DD/MM/YYYY') || E'\n'
    || '⏰ *Horário:* ' || v_horario_clean,
    jsonb_build_object('tipo', 'confirmacao', 'agendamento_id', v_ag.id, 'cliente_original', v_cli.nome)
  );

  IF coalesce(v_prof.telefone, '') <> '' THEN
    PERFORM private.queue_whatsapp_text(
      v_prof.telefone,
      E'💈 *Novo Agendamento (IA)* 💈\n\n👤 *Cliente:* ' || v_cli.nome || E'\n🛠️ *Serviço:* ' || v_ag.servico
      || E'\n📅 *Data:* ' || to_char(p_data, 'DD/MM/YYYY') || ' às ' || v_horario_clean,
      jsonb_build_object('tipo', 'aviso_barbeiro_novo', 'agendamento_id', v_ag.id, 'cliente_original', v_prof.nome)
    );
  END IF;

  RETURN jsonb_build_object('success', true, 'agendamento', to_jsonb(v_ag));
END;
$$;

CREATE OR REPLACE FUNCTION public.criar_agendamento_recorrente_rpc(p_form_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_email text;
  v_cli public.cliente%ROWTYPE;
  v_prof public.profissional%ROWTYPE;
  v_srv public.servico%ROWTYPE;
  v_dia_sel integer;
  v_qtd integer;
  v_freq text;
  v_horario text;
  v_dur integer;
  v_ini_min integer;
  v_fim_min integer;
  v_horario_fim text;
  v_data_atual date;
  v_data_oc date;
  v_ag public.agendamento%ROWTYPE;
  v_criados jsonb := '[]'::jsonb;
  v_i integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('error', 'Usuário não autenticado.');
  END IF;

  v_email := lower(coalesce(auth.jwt()->>'email', ''));
  SELECT * INTO v_cli FROM public.cliente WHERE lower(email) = v_email LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Cliente não encontrado.');
  END IF;

  v_dia_sel := coalesce((p_form_data->>'dia_semana')::integer, -1);
  IF v_dia_sel < 0 OR v_dia_sel > 6 THEN
    RETURN jsonb_build_object('error', 'Dia da semana inválido.');
  END IF;
  IF v_dia_sel = 1 THEN
    RETURN jsonb_build_object('error', 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha de terça a sábado.');
  END IF;

  SELECT * INTO v_prof FROM public.profissional WHERE id = p_form_data->>'profissional_id' AND ativo = true LIMIT 1;
  SELECT * INTO v_srv FROM public.servico WHERE id = p_form_data->>'servico_id' LIMIT 1;
  IF v_prof.id IS NULL OR v_srv.id IS NULL THEN
    RETURN jsonb_build_object('error', 'Profissional ou serviço não encontrado.');
  END IF;

  v_horario := left(trim(coalesce(p_form_data->>'horario', '')), 5);
  v_dur := coalesce(v_srv.duracao, 30);
  v_ini_min := split_part(v_horario, ':', 1)::integer * 60 + split_part(v_horario, ':', 2)::integer;
  v_fim_min := v_ini_min + v_dur;
  v_horario_fim := lpad((v_fim_min / 60)::text, 2, '0') || ':' || lpad((v_fim_min % 60)::text, 2, '0');
  v_qtd := least(greatest(coalesce((p_form_data->>'quantidade')::integer, 4), 1), 12);
  v_freq := coalesce(p_form_data->>'frequencia', 'semanal');

  v_data_atual := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  WHILE EXTRACT(DOW FROM v_data_atual)::integer <> v_dia_sel LOOP
    v_data_atual := v_data_atual + 1;
  END LOOP;

  FOR v_i IN 1..v_qtd LOOP
    v_data_oc := v_data_atual;
    IF EXTRACT(DOW FROM v_data_oc)::integer = 1 THEN
      v_data_oc := v_data_oc + 1;
    END IF;

    INSERT INTO public.agendamento (
      cliente_nome, cliente_telefone, profissional_id, profissional_nome,
      servico, data, horario, horario_fim, duracao_total, observacoes,
      status, confirmado_automaticamente, eh_recorrente
    )
    VALUES (
      v_cli.nome, v_cli.telefone, v_prof.id, v_prof.nome,
      v_srv.nome, v_data_oc, v_horario, v_horario_fim, v_dur,
      coalesce(nullif(p_form_data->>'observacoes', ''), 'Agendamento recorrente'),
      'confirmado', true, true
    )
    RETURNING * INTO v_ag;

    v_criados := v_criados || jsonb_build_array(to_jsonb(v_ag));

    IF v_freq = 'semanal' THEN
      v_data_atual := v_data_atual + 7;
    ELSIF v_freq = 'quinzenal' THEN
      v_data_atual := v_data_atual + 14;
    ELSE
      v_data_atual := (v_data_atual + interval '1 month')::date;
    END IF;
  END LOOP;

  IF jsonb_array_length(v_criados) > 0 THEN
    PERFORM private.queue_whatsapp_text(
      v_cli.telefone,
      E'💈 *Barbearia DeMattos* 💈\n\nOlá, *' || v_cli.nome || E'*! Seus ' || jsonb_array_length(v_criados)
      || E' agendamentos recorrentes foram confirmados. ✅\n✂️ *Profissional:* ' || v_prof.nome
      || E'\n🛠️ *Serviço:* ' || v_srv.nome || E'\n⏰ *Horário:* ' || v_horario,
      jsonb_build_object('tipo', 'confirmacao', 'cliente_original', v_cli.nome)
    );
  END IF;

  RETURN jsonb_build_object('success', true, 'quantidade', jsonb_array_length(v_criados), 'agendamentos', v_criados);
END;
$$;

CREATE OR REPLACE FUNCTION public.consumir_credito_ia_rpc(p_observacao text DEFAULT 'Consumo IA')
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_email text;
  v_cli_id text;
  v_new_credits numeric;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Usuário não autenticado.');
  END IF;

  v_email := lower(coalesce(auth.jwt()->>'email', ''));
  UPDATE public.cliente
  SET ai_credits = coalesce(ai_credits, 0) - 1
  WHERE lower(email) = v_email
    AND coalesce(ai_credits, 0) >= 1
  RETURNING id, ai_credits INTO v_cli_id, v_new_credits;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Créditos insuficientes');
  END IF;

  INSERT INTO public.transacao_credito (usuario_id, usuario_email, tipo, quantidade, observacao)
  VALUES (v_cli_id, v_email, 'consumo', 1, coalesce(nullif(p_observacao, ''), 'Consumo IA'));

  RETURN jsonb_build_object('success', true, 'novos_creditos', v_new_credits);
END;
$$;

REVOKE ALL ON FUNCTION public.criar_agendamento_publico_rpc(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.criar_agendamento_publico_rpc(jsonb) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.marcar_origem_whatsapp_rpc(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marcar_origem_whatsapp_rpc(text) TO authenticated;
REVOKE ALL ON FUNCTION public.cancelar_meu_agendamento_rpc(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancelar_meu_agendamento_rpc(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.reagendar_meu_agendamento_rpc(
  p_agendamento_id text,
  p_nova_data date,
  p_novo_horario text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_ag public.agendamento%ROWTYPE;
  v_is_owner boolean := false;
  v_cli_tel8 text;
  v_horario_clean text;
  v_dur integer;
  v_ini_min integer;
  v_fim_min integer;
  v_horario_fim text;
  v_conflito boolean;
  v_prof_tel text;
  v_data_br text;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('error', 'Usuário não autenticado.');
  END IF;

  IF p_agendamento_id IS NULL OR p_nova_data IS NULL OR coalesce(p_novo_horario, '') = '' THEN
    RETURN jsonb_build_object('error', 'Parâmetros incompletos para reagendamento.');
  END IF;

  SELECT * INTO v_ag FROM public.agendamento WHERE id = p_agendamento_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Agendamento não encontrado.');
  END IF;

  IF public.is_admin() THEN
    v_is_owner := true;
  ELSE
    IF EXTRACT(DOW FROM p_nova_data)::integer = 1 THEN
      RETURN jsonb_build_object('error', 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha outro dia.');
    END IF;

    SELECT right(regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g'), 8) INTO v_cli_tel8
    FROM public.cliente c
    WHERE lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    LIMIT 1;

    IF v_cli_tel8 <> '' AND right(regexp_replace(coalesce(v_ag.cliente_telefone, ''), '\D', '', 'g'), 8) = v_cli_tel8 THEN
      v_is_owner := true;
    ELSIF EXISTS (
      SELECT 1 FROM public.profissional pr
      WHERE pr.id = v_ag.profissional_id
        AND pr.ativo = true
        AND lower(pr.email) = lower(coalesce(auth.jwt()->>'email', ''))
    ) THEN
      v_is_owner := true;
    END IF;
  END IF;

  IF NOT v_is_owner THEN
    RETURN jsonb_build_object('error', 'Você não tem permissão para reagendar este agendamento.');
  END IF;

  v_horario_clean := left(trim(p_novo_horario), 5);
  v_dur := coalesce(v_ag.duracao_total, 30);
  v_ini_min := split_part(v_horario_clean, ':', 1)::integer * 60 + split_part(v_horario_clean, ':', 2)::integer;
  v_fim_min := v_ini_min + v_dur;
  v_horario_fim := lpad((v_fim_min / 60)::text, 2, '0') || ':' || lpad((v_fim_min % 60)::text, 2, '0');

  SELECT EXISTS (
    SELECT 1 FROM public.agendamento a
    WHERE a.id <> p_agendamento_id
      AND a.profissional_id = v_ag.profissional_id
      AND a.data = p_nova_data
      AND a.status IN ('pendente', 'confirmado')
      AND v_ini_min >= (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer)
      AND v_ini_min < coalesce(
        CASE WHEN coalesce(a.horario_fim, '') <> '' THEN
          split_part(a.horario_fim, ':', 1)::integer * 60 + split_part(a.horario_fim, ':', 2)::integer
        ELSE NULL END,
        (split_part(a.horario, ':', 1)::integer * 60 + split_part(a.horario, ':', 2)::integer + coalesce(a.duracao_total, 30))
      )
  ) INTO v_conflito;

  IF v_conflito THEN
    RETURN jsonb_build_object('error', 'Horário indisponível nesta data.');
  END IF;

  UPDATE public.horario_disponivel
  SET disponivel = true
  WHERE profissional_id = v_ag.profissional_id
    AND data = v_ag.data
    AND horario = v_ag.horario;

  UPDATE public.agendamento
  SET data = p_nova_data,
      horario = v_horario_clean,
      horario_fim = v_horario_fim
  WHERE id = p_agendamento_id
  RETURNING * INTO v_ag;

  UPDATE public.horario_disponivel
  SET disponivel = false
  WHERE profissional_id = v_ag.profissional_id
    AND data = p_nova_data
    AND horario = v_horario_clean;

  IF v_ag.status <> 'cancelado' THEN
    v_data_br := to_char(p_nova_data, 'DD/MM/YYYY');
    PERFORM private.queue_whatsapp_text(
      v_ag.cliente_telefone,
      E'💈 *Barbearia DeMattos* 💈\n\nOlá, *' || v_ag.cliente_nome || E'*! Seu horário foi reagendado. 🔄✅\n\n'
      || '✂️ *Profissional:* ' || coalesce(v_ag.profissional_nome, '') || E'\n'
      || '🛠️ *Serviço:* ' || v_ag.servico || E'\n'
      || '📅 *Nova Data:* ' || v_data_br || E'\n'
      || '⏰ *Novo Horário:* ' || v_horario_clean,
      jsonb_build_object('tipo', 'reagendamento', 'agendamento_id', v_ag.id, 'cliente_original', v_ag.cliente_nome)
    );

    SELECT telefone INTO v_prof_tel FROM public.profissional WHERE id = v_ag.profissional_id;
    IF coalesce(v_prof_tel, '') <> '' THEN
      PERFORM private.queue_whatsapp_text(
        v_prof_tel,
        E'💈 *Horário Atualizado* 💈\n\nCliente: *' || v_ag.cliente_nome || '*\nNova data: ' || v_data_br || ' às ' || v_horario_clean,
        jsonb_build_object('tipo', 'aviso_barbeiro_reagendamento', 'agendamento_id', v_ag.id, 'cliente_original', v_ag.profissional_nome)
      );
    END IF;
  END IF;

  RETURN jsonb_build_object('success', true, 'agendamento', to_jsonb(v_ag));
END;
$$;

REVOKE ALL ON FUNCTION public.reagendar_meu_agendamento_rpc(text, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reagendar_meu_agendamento_rpc(text, date, text) TO authenticated;
REVOKE ALL ON FUNCTION public.criar_agendamento_chat_rpc(text, text, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.criar_agendamento_chat_rpc(text, text, date, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.criar_agendamento_recorrente_rpc(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.criar_agendamento_recorrente_rpc(jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.consumir_credito_ia_rpc(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consumir_credito_ia_rpc(text) TO authenticated;

-- ============================================================================
-- 8. STRICT ROW LEVEL SECURITY (RLS) ON ALL SENSITIVE TABLES
-- ============================================================================

-- PROFILES: lock role and ai_credits against self-escalation
DROP POLICY IF EXISTS profiles_self_update ON public.profiles;
CREATE POLICY profiles_self_update ON public.profiles
  FOR UPDATE TO authenticated
  USING (id = auth.uid())
  WITH CHECK (
    id = auth.uid()
    AND role IS NOT DISTINCT FROM (SELECT p.role FROM public.profiles p WHERE p.id = auth.uid())
    AND ai_credits IS NOT DISTINCT FROM (SELECT p.ai_credits FROM public.profiles p WHERE p.id = auth.uid())
  );

-- CLIENTE: block anonymous read/insert/update; scope authenticated users to their own row
DROP POLICY IF EXISTS public_select_cliente ON public.cliente;
DROP POLICY IF EXISTS public_insert_cliente ON public.cliente;
DROP POLICY IF EXISTS public_update_cliente ON public.cliente;
DROP POLICY IF EXISTS cliente_self_select ON public.cliente;
DROP POLICY IF EXISTS cliente_self_insert ON public.cliente;
DROP POLICY IF EXISTS cliente_self_update ON public.cliente;

CREATE POLICY cliente_self_select ON public.cliente
  FOR SELECT TO authenticated
  USING (lower(email) = lower(coalesce(auth.jwt()->>'email', '')));

CREATE POLICY cliente_self_insert ON public.cliente
  FOR INSERT TO authenticated
  WITH CHECK (
    lower(email) = lower(coalesce(auth.jwt()->>'email', ''))
    AND coalesce(ai_credits, 0) = 0
    AND senha_canal IS NULL
  );

CREATE POLICY cliente_self_update ON public.cliente
  FOR UPDATE TO authenticated
  USING (lower(email) = lower(coalesce(auth.jwt()->>'email', '')))
  WITH CHECK (
    lower(email) = lower(coalesce(auth.jwt()->>'email', ''))
    AND senha_canal IS NULL
    AND ai_credits IS NOT DISTINCT FROM (
      SELECT c.ai_credits FROM public.cliente c WHERE lower(c.email) = lower(coalesce(auth.jwt()->>'email', '')) LIMIT 1
    )
  );

-- AGENDAMENTO: block anonymous read/insert/update; scope clients and barbers
DROP POLICY IF EXISTS public_read_agendamento ON public.agendamento;
DROP POLICY IF EXISTS public_insert_agendamento ON public.agendamento;
DROP POLICY IF EXISTS public_update_agendamento ON public.agendamento;
DROP POLICY IF EXISTS agendamento_self_select ON public.agendamento;
DROP POLICY IF EXISTS agendamento_profissional_all ON public.agendamento;

CREATE POLICY agendamento_self_select ON public.agendamento
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
        AND length(regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g')) >= 8
        AND right(regexp_replace(coalesce(agendamento.cliente_telefone, ''), '\D', '', 'g'), 8)
          = right(regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g'), 8)
    )
  );

CREATE POLICY agendamento_profissional_all ON public.agendamento
  FOR ALL TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.profissional pr
      WHERE pr.id = agendamento.profissional_id
        AND pr.ativo = true
        AND lower(pr.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.profissional pr
      WHERE pr.id = agendamento.profissional_id
        AND pr.ativo = true
        AND lower(pr.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

-- PROFISSIONAL: block anonymous select (protects senha_acesso/email/telefone); use get_profissionais_publicos()
DROP POLICY IF EXISTS public_read_profissional ON public.profissional;
DROP POLICY IF EXISTS profissional_self_select ON public.profissional;

CREATE POLICY profissional_self_select ON public.profissional
  FOR SELECT TO authenticated
  USING (lower(email) = lower(coalesce(auth.jwt()->>'email', '')));

-- CONVERSA_DEMATTOS: scope strictly to authenticated owner
DROP POLICY IF EXISTS public_all_conversa_demattos ON public.conversa_demattos;
DROP POLICY IF EXISTS conversa_demattos_self_all ON public.conversa_demattos;

CREATE POLICY conversa_demattos_self_all ON public.conversa_demattos
  FOR ALL TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = conversa_demattos.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = conversa_demattos.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

-- ITEM_CARRINHO: scope strictly to authenticated owner
DROP POLICY IF EXISTS public_all_item_carrinho ON public.item_carrinho;
DROP POLICY IF EXISTS item_carrinho_self_all ON public.item_carrinho;

CREATE POLICY item_carrinho_self_all ON public.item_carrinho
  FOR ALL TO authenticated
  USING (lower(cliente_email) = lower(coalesce(auth.jwt()->>'email', '')))
  WITH CHECK (lower(cliente_email) = lower(coalesce(auth.jwt()->>'email', '')));

-- TENTATIVA_COMPRA & COMPRA: scope strictly to authenticated owner
DROP POLICY IF EXISTS public_select_tentativa_compra ON public.tentativa_compra;
DROP POLICY IF EXISTS public_insert_tentativa_compra ON public.tentativa_compra;
DROP POLICY IF EXISTS public_update_tentativa_compra ON public.tentativa_compra;
DROP POLICY IF EXISTS tentativa_compra_self_select ON public.tentativa_compra;
DROP POLICY IF EXISTS compra_self_select ON public.compra;

CREATE POLICY tentativa_compra_self_select ON public.tentativa_compra
  FOR SELECT TO authenticated
  USING (lower(cliente_email) = lower(coalesce(auth.jwt()->>'email', '')));

CREATE POLICY compra_self_select ON public.compra
  FOR SELECT TO authenticated
  USING (lower(cliente_email) = lower(coalesce(auth.jwt()->>'email', '')));

-- CONFIGURACAO: expose ONLY non-sensitive public display keys to anonymous visitors
DROP POLICY IF EXISTS public_read_configuracao ON public.configuracao;
DROP POLICY IF EXISTS public_read_configuracao_segura ON public.configuracao;

CREATE POLICY public_read_configuracao_segura ON public.configuracao
  FOR SELECT TO public
  USING (
    chave IN (
      'endereco',
      'telefone',
      'horario_semana',
      'horario_sabado',
      'horario_domingo',
      'instagram_secao_ativa',
      'email_suporte_tecnico',
      'whatsapp_logo_url'
    )
  );

-- CONFIGURACAO_ASSISTENTE: safe public voice settings read
DROP POLICY IF EXISTS public_read_configuracao_assistente ON public.configuracao_assistente;
CREATE POLICY public_read_configuracao_assistente ON public.configuracao_assistente
  FOR SELECT TO public
  USING (true);

-- HORARIO_DISPONIVEL: admin-only table; public reads go through get_horarios_disponiveis_publico()
DROP POLICY IF EXISTS public_read_horario_disponivel ON public.horario_disponivel;
DROP POLICY IF EXISTS public_update_horario_disponivel ON public.horario_disponivel;

-- DEPOIMENTO: public reads approved only; authenticated clients manage only their own unapproved reviews
DROP POLICY IF EXISTS public_insert_depoimento ON public.depoimento;
DROP POLICY IF EXISTS depoimento_self_select ON public.depoimento;
DROP POLICY IF EXISTS depoimento_self_insert ON public.depoimento;
DROP POLICY IF EXISTS depoimento_self_update ON public.depoimento;
DROP POLICY IF EXISTS depoimento_self_delete ON public.depoimento;

CREATE POLICY depoimento_self_select ON public.depoimento
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = depoimento.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

CREATE POLICY depoimento_self_insert ON public.depoimento
  FOR INSERT TO authenticated
  WITH CHECK (
    coalesce(aprovado, false) = false
    AND EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = depoimento.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

CREATE POLICY depoimento_self_update ON public.depoimento
  FOR UPDATE TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = depoimento.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  )
  WITH CHECK (
    coalesce(aprovado, false) = false
    AND EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = depoimento.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

CREATE POLICY depoimento_self_delete ON public.depoimento
  FOR DELETE TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.cliente c
      WHERE c.id = depoimento.cliente_id
        AND lower(c.email) = lower(coalesce(auth.jwt()->>'email', ''))
    )
  );

-- ============================================================================
-- 9. STORAGE BUCKET & OBJECT HARDENING (public-media)
-- ============================================================================
UPDATE storage.buckets
SET file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'application/pdf']
WHERE id = 'public-media';

DROP POLICY IF EXISTS public_insert_media ON storage.objects;
DROP POLICY IF EXISTS public_update_media ON storage.objects;
DROP POLICY IF EXISTS public_delete_media ON storage.objects;
DROP POLICY IF EXISTS admin_manage_media ON storage.objects;
DROP POLICY IF EXISTS authenticated_upload_client_media ON storage.objects;

CREATE POLICY admin_manage_media ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id = 'public-media' AND public.is_admin())
  WITH CHECK (bucket_id = 'public-media' AND public.is_admin());

CREATE POLICY authenticated_upload_client_media ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'public-media' AND name LIKE 'client-uploads/%');

NOTIFY pgrst, 'reload schema';
