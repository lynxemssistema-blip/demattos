import { supabase } from '@/lib/supabaseClient';
import { supabaseEntities } from './supabaseEntities';
import { invokeSupabaseFunction } from './supabaseFunctions';

// Cliente universal conectado 100% ao Supabase (Zero dependência Base44)
export const base44 = {
  entities: supabaseEntities,
  asServiceRole: {
    entities: supabaseEntities,
    functions: {
      invoke: (name, params) => invokeSupabaseFunction(name, params)
    }
  },
  functions: {
    invoke: (functionName, params) => invokeSupabaseFunction(functionName, params)
  },
  auth: {
    async isAuthenticated() {
      const { data: { session } } = await supabase.auth.getSession();
      return !!session;
    },
    async me() {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) return null;
      const { data: profile } = await supabase
        .from('profiles')
        .select('*')
        .eq('id', user.id)
        .maybeSingle();

      const userEmail = (user.email || '').toLowerCase().trim();
      let role = profile?.role || user.user_metadata?.role || 'user';

      if (role !== 'admin' && role !== 'superadmin') {
        try {
          const { data: rpcIsAdmin, error: rpcErr } = await supabase.rpc('is_admin');
          if (!rpcErr && rpcIsAdmin) {
            role = 'admin';
          }
        } catch {
          // Ignora falhas de RPC
        }
      }

      const isAdmin = role === 'admin' || role === 'superadmin';

      return {
        id: user.id,
        email: user.email,
        full_name: profile?.full_name || user.user_metadata?.full_name || user.email,
        role,
        isAdmin,
        ai_credits: profile?.ai_credits || 0,
        profissao: profile?.profissao || null,
        must_change_password: !!user.user_metadata?.must_change_password
      };
    },
    async logout(redirectUrl) {
      await supabase.auth.signOut();
      if (redirectUrl) {
        window.location.href = redirectUrl;
      }
    },
    redirectToLogin(redirectUrl) {
      const target = redirectUrl ? `/Login?redirect=${encodeURIComponent(redirectUrl)}` : '/Login';
      window.location.href = target;
    }
  },
  integrations: {
    Core: {
      async UploadFile({ file }) {
        if (!file) throw new Error('Arquivo não fornecido.');
        const ALLOWED_TYPES = new Set([
          'image/jpeg',
          'image/png',
          'image/webp',
          'image/gif',
          'application/pdf',
        ]);
        const ALLOWED_EXTS = new Set(['jpg', 'jpeg', 'png', 'webp', 'gif', 'pdf']);
        const MAX_SIZE_BYTES = 5 * 1024 * 1024; // 5 MB

        if (file.size > MAX_SIZE_BYTES) {
          throw new Error('O arquivo excede o tamanho máximo permitido (5 MB).');
        }
        if (file.type && !ALLOWED_TYPES.has(file.type)) {
          throw new Error('Tipo de arquivo não permitido. Envie apenas imagens (JPG, PNG, WEBP, GIF) ou PDF.');
        }

        const rawExt = file.name ? file.name.split('.').pop().toLowerCase().replace(/[^a-z0-9]/g, '') : '';
        const mimeToExt = {
          'image/jpeg': 'jpg',
          'image/png': 'png',
          'image/webp': 'webp',
          'image/gif': 'gif',
          'application/pdf': 'pdf',
        };
        const safeExt = ALLOWED_EXTS.has(rawExt) ? rawExt : (mimeToExt[file.type] || null);
        if (!safeExt) {
          throw new Error('Extensão de arquivo não permitida.');
        }

        let isAdminUpload = false;
        try {
          const { data: adminOk } = await supabase.rpc('is_admin');
          isAdminUpload = !!adminOk;
        } catch {
          isAdminUpload = false;
        }

        const rand = Math.random().toString(36).substring(2, 10);
        const baseName = `${Date.now()}_${rand}.${safeExt}`;
        const fileName = isAdminUpload ? baseName : `client-uploads/${baseName}`;

        const { error } = await supabase.storage
          .from('public-media')
          .upload(fileName, file, { cacheControl: '3600', upsert: false, contentType: file.type || undefined });

        if (error) {
          console.error('Erro no upload de arquivo:', error);
          throw error;
        }

        const { data: publicUrlData } = supabase.storage
          .from('public-media')
          .getPublicUrl(fileName);

        return { file_url: publicUrlData.publicUrl };
      }
    }
  },
  appLogs: {
    async logUserInApp() {
      // Telemetria interna desativada (sem Base44)
    }
  },
  supabase
};

// Aliases para exportação padrão
export const api = base44;
export const db = supabaseEntities;
