import React, { useState, useEffect } from 'react';
import { base44 } from '@/api/base44Client';
import { supabase, supabaseAdmin } from '@/lib/supabaseClient';
import { useAuth } from '@/lib/AuthContext';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Scissors, Mail, Lock, User, Phone, ArrowLeft, Loader2 } from 'lucide-react';
import { Link, useNavigate, useLocation } from 'react-router-dom';
import { toast } from 'sonner';

export default function Login() {
  const navigate = useNavigate();
  const location = useLocation();
  const { user, checkAppState, logout } = useAuth();

  const queryParams = new URLSearchParams(location.search);
  const redirectUrl = queryParams.get('redirect') || '/';
  const initialMode = queryParams.get('mode') === 'reset' ? 'reset' : 'login';

  const [mode, setMode] = useState(initialMode); // 'login' | 'signup' | 'forgot' | 'reset'
  const [loading, setLoading] = useState(false);

  // Form states
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [nome, setNome] = useState('');
  const [telefone, setTelefone] = useState('');
  const [recoveryIdentifier, setRecoveryIdentifier] = useState('');
  const [tempPasswordBanner, setTempPasswordBanner] = useState('');

  useEffect(() => {
    if (queryParams.get('mode') === 'reset' || (location.hash && location.hash.includes('type=recovery')) || user?.must_change_password) {
      setMode('reset');
    }
    const { data: authListener } = supabase.auth.onAuthStateChange((event) => {
      if (event === 'PASSWORD_RECOVERY') {
        setMode('reset');
      }
    });
    return () => {
      authListener?.subscription?.unsubscribe();
    };
  }, [location, user?.must_change_password]);

  const handleLogin = async (e) => {
    e.preventDefault();
    if (!email || !password) {
      toast.error('Preencha seu e-mail e senha.');
      return;
    }

    try {
      setLoading(true);
      const { data, error } = await supabase.auth.signInWithPassword({
        email: email.trim().toLowerCase(),
        password
      });

      if (error) {
        if (error.message.includes('Invalid login credentials')) {
          throw new Error('E-mail ou senha incorretos.');
        }
        throw error;
      }

      const mustChange = !!data?.user?.user_metadata?.must_change_password;
      if (checkAppState) await checkAppState();

      if (mustChange) {
        setTempPasswordBanner('');
        setPassword('');
        setMode('reset');
        toast.info('Acesso liberado! Agora digite sua nova senha pessoal.');
        return;
      }

      toast.success('Login realizado com sucesso!');

      // Redireciona para onde o usuário queria ir
      setTimeout(() => {
        navigate(redirectUrl);
      }, 300);
    } catch (err) {
      console.error('Erro de login:', err);
      toast.error(err.message || 'Erro ao realizar login.');
    } finally {
      setLoading(false);
    }
  };

  const handleSignUp = async (e) => {
    e.preventDefault();
    if (!email || !password || !nome) {
      toast.error('Preencha nome, e-mail e senha.');
      return;
    }

    if (password.length < 6) {
      toast.error('A senha deve ter no mínimo 6 caracteres.');
      return;
    }

    try {
      setLoading(true);
      const cleanEmail = email.trim().toLowerCase();

      const { data, error } = await supabase.auth.signUp({
        email: cleanEmail,
        password,
        options: {
          data: {
            full_name: nome.trim(),
            phone: telefone.trim()
          }
        }
      });

      if (error) throw error;

      // Verificar se o cliente veio pelo link de convite do WhatsApp ou se já recebeu convite em conversa_whatsapp
      const rawTel = (telefone || '').replace(/\D/g, '');
      let veioDoWhatsApp = false;
      try {
        if (window.localStorage.getItem('demattos_origem_whatsapp') === 'true') {
          veioDoWhatsApp = true;
        } else if (rawTel.length >= 8) {
          const { data: convMsgs } = await supabaseAdmin
            .from('conversa_whatsapp')
            .select('id, dados_extraidos')
            .ilike('telefone_cliente', `%${rawTel.slice(-8)}%`)
            .limit(10);
          if ((convMsgs || []).some(r => !r.dados_extraidos?.status || r.dados_extraidos.status === 'enviado')) {
            veioDoWhatsApp = true;
          }
        }
      } catch {
        // Segue normalmente
      }

      // Cria ou atualiza o registro na tabela cliente marcando cadastrado_via_whatsapp quando originado do convite
      const payloadCliente = {
        nome: nome.trim(),
        email: cleanEmail,
        telefone: rawTel || telefone.trim() || '',
        tem_canal: true,
        ...(veioDoWhatsApp ? { cadastrado_via_whatsapp: true } : {})
      };

      const { error: clienteErr } = await supabase.from('cliente').upsert(payloadCliente, { onConflict: 'email' });

      if (clienteErr) {
        console.warn('Registro de cliente criado com aviso:', clienteErr.message);
      } else if (veioDoWhatsApp) {
        try { window.localStorage.removeItem('demattos_origem_whatsapp'); } catch {}
      }

      toast.success('Conta criada com sucesso!');
      if (checkAppState) await checkAppState();

      setTimeout(() => {
        navigate(redirectUrl);
      }, 500);
    } catch (err) {
      console.error('Erro de cadastro:', err);
      toast.error(err.message || 'Erro ao criar conta.');
    } finally {
      setLoading(false);
    }
  };

  const handleForgotPassword = async (e) => {
    e.preventDefault();
    if (!recoveryIdentifier.trim()) {
      toast.error('Informe seu e-mail ou WhatsApp cadastrado.');
      return;
    }

    try {
      setLoading(true);
      const res = await base44.functions.invoke('solicitarSenhaTemporaria', {
        identificador: recoveryIdentifier.trim()
      });

      if (!res?.data?.success) {
        throw new Error(res?.data?.error || 'Não foi possível enviar a senha temporária.');
      }

      if (res.data.email) {
        setEmail(res.data.email);
      }
      setPassword('');
      setTempPasswordBanner(
        `Senha temporária enviada para o WhatsApp ${res.data.maskedPhone}! Digite a senha recebida abaixo para entrar e cadastrar sua nova senha.`
      );
      toast.success('Senha temporária enviada no seu WhatsApp!');
      setMode('login');
    } catch (err) {
      toast.error(err.message || 'Erro ao enviar senha temporária.');
    } finally {
      setLoading(false);
    }
  };

  const handleResetPassword = async (e) => {
    e.preventDefault();
    if (!newPassword) {
      toast.error('Informe sua nova senha.');
      return;
    }
    if (newPassword.length < 6) {
      toast.error('A senha deve ter no mínimo 6 caracteres.');
      return;
    }
    if (newPassword !== confirmPassword) {
      toast.error('As senhas não coincidem.');
      return;
    }

    try {
      setLoading(true);
      const { data, error } = await supabase.auth.updateUser({
        password: newPassword,
        data: {
          must_change_password: false,
          temp_password_issued_at: null
        }
      });
      if (error) throw error;

      setNewPassword('');
      setConfirmPassword('');
      setTempPasswordBanner('');
      toast.success('Nova senha salva com sucesso! Você já está conectado.');
      if (checkAppState) await checkAppState();
      const targetUrl = (redirectUrl && !redirectUrl.toLowerCase().startsWith('/login')) ? redirectUrl : '/';
      setTimeout(() => {
        navigate(targetUrl);
      }, 400);
    } catch (err) {
      console.error('Erro ao redefinir senha:', err);
      toast.error(err.message || 'Erro ao redefinir senha.');
    } finally {
      setLoading(false);
    }
  };

  return (
    <div className="min-h-screen min-h-[100dvh] bg-[#0a0a0a] text-white flex flex-col justify-center items-center px-4 py-12 pt-[max(4rem,env(safe-area-inset-top))] pb-[max(2rem,env(safe-area-inset-bottom))] relative overflow-x-hidden">
      {/* Background Decorativo */}
      <div className="absolute inset-0 bg-[radial-gradient(circle_at_top,_var(--tw-gradient-stops))] from-[#D4AF37]/10 via-black to-black opacity-60 pointer-events-none" />

      {/* Voltar para Home */}
      <Link 
        to="/" 
        className="absolute top-4 left-4 sm:top-6 sm:left-6 flex items-center gap-2 text-gray-400 hover:text-[#D4AF37] transition-colors z-20 pt-[env(safe-area-inset-top)]"
      >
        <ArrowLeft className="w-5 h-5" />
        <span className="text-sm font-medium">Voltar para o site</span>
      </Link>

      <div className="relative z-10 w-full max-w-md">
        {/* Logo / Header */}
        <div className="text-center mb-8">
          <div className="inline-flex items-center justify-center w-16 h-16 rounded-full bg-[#161616] border border-[#D4AF37]/40 mb-4 shadow-lg shadow-[#D4AF37]/5">
            <Scissors className="w-8 h-8 text-[#D4AF37]" />
          </div>
          <h1 className="text-3xl font-bold tracking-tight text-white font-serif">
            BARBEARIA <span className="text-[#D4AF37]">DEMATTOS</span>
          </h1>
          <p className="text-gray-400 text-sm mt-1">
            {mode === 'signup' && 'Crie sua conta para acessar seus agendamentos'}
            {mode === 'login' && 'Acesse seu painel com e-mail e senha'}
            {mode === 'forgot' && 'Recupere o acesso à sua conta'}
            {mode === 'reset' && 'Crie sua nova senha de acesso'}
          </p>
        </div>

        {/* Card de Autenticação */}
        <Card className="bg-[#121212]/90 border border-white/10 backdrop-blur-xl shadow-2xl text-white">
          <CardHeader className="pb-4">
            {/* Alternador de Modo: Entrar / Criar Conta */}
            {mode !== 'forgot' && mode !== 'reset' && (
              <div className="flex rounded-lg bg-black/40 p-1 border border-white/5 mb-2">
                <button
                  type="button"
                  onClick={() => setMode('login')}
                  className={`flex-1 py-2 text-sm font-medium rounded-md transition-all ${
                    mode === 'login'
                      ? 'bg-[#D4AF37] text-black shadow-md'
                      : 'text-gray-400 hover:text-white'
                  }`}
                >
                  Entrar
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setTempPasswordBanner('');
                    setMode('signup');
                  }}
                  className={`flex-1 py-2 text-sm font-medium rounded-md transition-all ${
                    mode === 'signup'
                      ? 'bg-[#D4AF37] text-black shadow-md'
                      : 'text-gray-400 hover:text-white'
                  }`}
                >
                  Criar Conta
                </button>
              </div>
            )}

            {mode === 'forgot' && (
              <CardTitle className="text-xl text-center text-[#D4AF37]">
                Recuperar Senha via WhatsApp
              </CardTitle>
            )}
          </CardHeader>

          <CardContent>
            {/* Formulário de Login */}
            {mode === 'login' && (
              <form onSubmit={handleLogin} className="space-y-4">
                {tempPasswordBanner && (
                  <div className="rounded-lg border border-[#D4AF37]/40 bg-[#D4AF37]/10 p-3 text-xs text-amber-200 leading-relaxed">
                    {tempPasswordBanner}
                  </div>
                )}

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">E-mail</Label>
                  <div className="relative">
                    <Mail className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="email"
                      required
                      placeholder="seu@email.com"
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37] focus:ring-[#D4AF37]"
                    />
                  </div>
                </div>

                <div className="space-y-2">
                  <div className="flex justify-between items-center">
                    <Label className="text-xs uppercase tracking-wider text-gray-400">Senha</Label>
                    <button
                      type="button"
                      onClick={() => {
                        setRecoveryIdentifier(email);
                        setMode('forgot');
                      }}
                      className="text-xs text-[#D4AF37] hover:underline"
                    >
                      Esqueceu a senha?
                    </button>
                  </div>
                  <div className="relative">
                    <Lock className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="password"
                      required
                      placeholder="••••••••"
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37] focus:ring-[#D4AF37]"
                    />
                  </div>
                </div>

                <Button
                  type="submit"
                  disabled={loading}
                  className="w-full bg-[#D4AF37] hover:bg-[#B8973D] text-black font-semibold py-6 transition-all duration-300 mt-2"
                >
                  {loading ? (
                    <>
                      <Loader2 className="w-4 h-4 animate-spin mr-2" />
                      Entrando...
                    </>
                  ) : (
                    'ENTRAR NO CANAL'
                  )}
                </Button>
              </form>
            )}

            {/* Formulário de Cadastro */}
            {mode === 'signup' && (
              <form onSubmit={handleSignUp} className="space-y-4">
                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">Nome Completo</Label>
                  <div className="relative">
                    <User className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="text"
                      required
                      placeholder="Seu nome"
                      value={nome}
                      onChange={(e) => setNome(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">Telefone / WhatsApp</Label>
                  <div className="relative">
                    <Phone className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="tel"
                      placeholder="(31) 99999-9999"
                      value={telefone}
                      onChange={(e) => setTelefone(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">E-mail</Label>
                  <div className="relative">
                    <Mail className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="email"
                      required
                      placeholder="seu@email.com"
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">Senha (mínimo 6 caracteres)</Label>
                  <div className="relative">
                    <Lock className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="password"
                      required
                      placeholder="••••••••"
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <Button
                  type="submit"
                  disabled={loading}
                  className="w-full bg-[#D4AF37] hover:bg-[#B8973D] text-black font-semibold py-6 transition-all duration-300 mt-2"
                >
                  {loading ? (
                    <>
                      <Loader2 className="w-4 h-4 animate-spin mr-2" />
                      Criando conta...
                    </>
                  ) : (
                    'CRIAR MINHA CONTA'
                  )}
                </Button>
              </form>
            )}

            {/* Recuperação de Senha via WhatsApp */}
            {mode === 'forgot' && (
              <form onSubmit={handleForgotPassword} className="space-y-4">
                <p className="text-gray-400 text-sm">
                  Informe seu e-mail ou WhatsApp cadastrado. Enviaremos uma senha temporária no seu WhatsApp para você entrar e criar sua nova senha.
                </p>

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">E-mail ou WhatsApp</Label>
                  <div className="relative">
                    <Phone className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="text"
                      required
                      placeholder="seu@email.com ou (31) 99999-9999"
                      value={recoveryIdentifier}
                      onChange={(e) => setRecoveryIdentifier(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <Button
                  type="submit"
                  disabled={loading}
                  className="w-full bg-[#D4AF37] hover:bg-[#B8973D] text-black font-semibold py-6"
                >
                  {loading ? (
                    <>
                      <Loader2 className="w-4 h-4 animate-spin mr-2" />
                      Enviando...
                    </>
                  ) : (
                    'Enviar Senha Temporária no WhatsApp'
                  )}
                </Button>

                <div className="text-center pt-2">
                  <button
                    type="button"
                    onClick={() => setMode('login')}
                    className="text-sm text-gray-400 hover:text-white underline"
                  >
                    Voltar para o login
                  </button>
                </div>
              </form>
            )}

            {/* Redefinição de Nova Senha */}
            {mode === 'reset' && (
              <form onSubmit={handleResetPassword} className="space-y-4">
                {user?.must_change_password ? (
                  <div className="rounded-lg border border-[#D4AF37]/40 bg-[#D4AF37]/10 p-3 text-xs text-amber-200 leading-relaxed">
                    Acesso com senha temporária confirmado! Digite abaixo sua nova senha pessoal para continuar usando o app.
                  </div>
                ) : (
                  <p className="text-gray-300 text-sm">
                    Crie sua nova senha segura para acessar sua conta na Barbearia DeMattos.
                  </p>
                )}

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">Nova Senha (mínimo 6 caracteres)</Label>
                  <div className="relative">
                    <Lock className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="password"
                      required
                      placeholder="••••••••"
                      value={newPassword}
                      onChange={(e) => setNewPassword(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <div className="space-y-2">
                  <Label className="text-xs uppercase tracking-wider text-gray-400">Confirmar Nova Senha</Label>
                  <div className="relative">
                    <Lock className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-500" />
                    <Input
                      type="password"
                      required
                      placeholder="••••••••"
                      value={confirmPassword}
                      onChange={(e) => setConfirmPassword(e.target.value)}
                      className="pl-10 bg-black/50 border-white/10 text-white placeholder:text-gray-600 focus:border-[#D4AF37]"
                    />
                  </div>
                </div>

                <Button
                  type="submit"
                  disabled={loading}
                  className="w-full bg-[#D4AF37] hover:bg-[#B8973D] text-black font-semibold py-6 transition-all duration-300 mt-2"
                >
                  {loading ? (
                    <>
                      <Loader2 className="w-4 h-4 animate-spin mr-2" />
                      Atualizando senha...
                    </>
                  ) : (
                    'SALVAR NOVA SENHA'
                  )}
                </Button>

                <div className="text-center pt-2">
                  <button
                    type="button"
                    onClick={async () => {
                      if (user?.must_change_password && logout) {
                        await logout(false);
                      }
                      setMode('login');
                    }}
                    className="text-sm text-gray-400 hover:text-white underline"
                  >
                    {user?.must_change_password ? 'Sair e voltar para o login' : 'Voltar para o login'}
                  </button>
                </div>
              </form>
            )}

            {/* Link Acesso Profissional */}
            <div className="mt-6 pt-6 border-t border-white/5 text-center">
              <Link 
                to="/AgendaProfissional" 
                className="text-xs text-gray-500 hover:text-[#D4AF37] transition-colors"
              >
                É profissional da barbearia? Acessar Agenda do Profissional
              </Link>
            </div>
          </CardContent>
        </Card>
      </div>
    </div>
  );
}
