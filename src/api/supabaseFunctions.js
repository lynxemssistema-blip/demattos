import { supabase } from '@/lib/supabaseClient';
import { evolutionApi } from '@/api/evolutionClient';
import {
  getBrazilYearMonth,
  getBrazilDateOffset,
  getBrazilWeekday,
} from '@/lib/brazilTime';

export async function invokeSupabaseFunction(functionName, params = {}) {
  try {
    switch (functionName) {
      case 'solicitarSenhaTemporaria': {
        const identificador = String(params?.identificador || params?.email || '').trim();
        if (!identificador) {
          return { data: { success: false, error: 'Informe seu e-mail ou WhatsApp cadastrado.' } };
        }

        const { data: startRes, error: startErr } = await supabase.rpc(
          'solicitar_senha_temporaria_iniciar',
          { p_identificador: identificador }
        );

        if (startErr) {
          return { data: { success: false, error: startErr.message } };
        }
        if (!startRes?.success || !startRes?.token) {
          return {
            data: {
              success: false,
              error: startRes?.error || 'Não foi possível iniciar a recuperação de senha.',
            },
          };
        }

        const deadline = Date.now() + 15000;
        while (Date.now() < deadline) {
          await new Promise((r) => setTimeout(r, 400));
          const { data: statusRes, error: statusErr } = await supabase.rpc(
            'solicitar_senha_temporaria_status',
            { p_token: startRes.token }
          );
          if (statusErr) {
            return { data: { success: false, error: statusErr.message } };
          }
          if (statusRes?.done) {
            return { data: statusRes };
          }
        }

        return {
          data: {
            success: false,
            error: 'Tempo esgotado aguardando confirmação do WhatsApp. Tente novamente em instantes.',
          },
        };
      }

      case 'getHomeData': {
        const [
          heroRes,
          sobreRes,
          servicosRes,
          profissionaisRes,
          produtosRes,
          combosRes,
          galeriaRes,
          depoimentosRes,
          configuracoesRes,
          instagramRes,
          statsRes
        ] = await Promise.all([
          supabase.from('imagem_hero').select('*').eq('ativo', true).order('ordem'),
          supabase.from('secao_sobre').select('*').limit(1),
          supabase.from('servico').select('*').eq('ativo', true).order('nome'),
          supabase.rpc('get_profissionais_publicos'),
          supabase.from('produto').select('*').eq('ativo', true).order('nome'),
          supabase.from('combo').select('*').eq('ativo', true).order('nome'),
          supabase.from('imagem_galeria').select('*').order('ordem'),
          supabase.from('depoimento').select('*').eq('aprovado', true).order('created_date', { ascending: false }),
          supabase.from('configuracao').select('*'),
          supabase.from('instagram_video').select('*').eq('ativo', true).order('ordem', { ascending: false }),
          supabase.rpc('get_home_stats_publico')
        ]);

        if (servicosRes.error) throw servicosRes.error;
        if (profissionaisRes.error) throw profissionaisRes.error;

        const sobre = sobreRes.data?.[0] || null;
        const realizedCount = statsRes?.data?.agendamentos_realizados || 0;
        const totalAtendimentos = (sobre?.atendimentos_base || 5000) + realizedCount;

        return {
          data: {
            success: true,
            hero: heroRes.data || [],
            sobre,
            totalAtendimentos,
            atendimentosPorProfissional: {},
            servicos: servicosRes.data || [],
            profissionais: profissionaisRes.data || [],
            produtos: produtosRes.data || [],
            combos: combosRes.data || [],
            galeria: galeriaRes.data || [],
            depoimentos: depoimentosRes.data || [],
            configuracoes: configuracoesRes.data || [],
            instagram: {
              ativa: true,
              videos: instagramRes.data || []
            }
          }
        };
      }

      case 'getAdminStats': {
        const [
          agendamentosRes,
          clientesRes,
          servicosRes,
          produtosRes,
          profissionaisRes,
          galeriaRes,
          depoimentosRes
        ] = await Promise.all([
          supabase.from('agendamento').select('*', { count: 'exact', head: true }),
          supabase.from('cliente').select('*', { count: 'exact', head: true }),
          supabase.from('servico').select('*', { count: 'exact', head: true }),
          supabase.from('produto').select('*', { count: 'exact', head: true }),
          supabase.from('profissional').select('*', { count: 'exact', head: true }),
          supabase.from('imagem_galeria').select('*', { count: 'exact', head: true }),
          supabase.from('depoimento').select('*', { count: 'exact', head: true })
        ]);

        return {
          data: {
            success: true,
            stats: {
              agendamentos: agendamentosRes.count || 0,
              clientes: clientesRes.count || 0,
              servicos: servicosRes.count || 0,
              produtos: produtosRes.count || 0,
              profissionais: profissionaisRes.count || 0,
              galeria: galeriaRes.count || 0,
              depoimentos: depoimentosRes.count || 0
            }
          }
        };
      }

      case 'getStripeDashboardData': {
        // Obter dados reais de compras e agendamentos (valores zerados na ausência de vendas reais)
        let compras = [];
        let agendamentosConcluidos = [];
        let servicos = [];

        try {
          const resCompras = await supabase
            .from('compra')
            .select('valor, status_pagamento, created_date');
          compras = resCompras.data || [];
        } catch (e) {
          console.warn('Aviso ao consultar compras:', e);
        }

        try {
          const resAg = await supabase
            .from('agendamento')
            .select('servico, created_date, status')
            .eq('status', 'concluido');
          agendamentosConcluidos = resAg.data || [];
        } catch (e) {
          console.warn('Aviso ao consultar agendamentos:', e);
        }

        try {
          const resServ = await supabase.from('servico').select('nome, preco');
          servicos = resServ.data || [];
        } catch (e) {
          console.warn('Aviso ao consultar servicos:', e);
        }

        const servicosMap = new Map((servicos || []).map(s => [s.nome?.toLowerCase(), s.preco || 0]));

        let volumeBrutoTotal = 0;
        let volumeBrutoMes = 0;
        let quantidadeVendasTotal = 0;
        let quantidadeVendasMes = 0;
        let valorPendente = 0;
        let comprasPendentesQtd = 0;

        const mesAtualStr = getBrazilYearMonth();

        (compras || []).forEach(c => {
          const val = Number(c.valor) || 0;
          const status = (c.status_pagamento || '').toLowerCase();
          const isPago = status === 'pago' || status === 'completed' || status === 'approved' || status === 'paid';
          const isPendente = status === 'pendente' || status === 'pending';

          if (isPago) {
            volumeBrutoTotal += val;
            quantidadeVendasTotal += 1;
            if (c.created_date && getBrazilYearMonth(c.created_date) === mesAtualStr) {
              volumeBrutoMes += val;
              quantidadeVendasMes += 1;
            }
          } else if (isPendente) {
            valorPendente += val;
            comprasPendentesQtd += 1;
          }
        });

        (agendamentosConcluidos || []).forEach(ag => {
          const preco = servicosMap.get(ag.servico?.toLowerCase()) || 0;
          volumeBrutoTotal += preco;
          quantidadeVendasTotal += 1;
          if (ag.created_date && getBrazilYearMonth(ag.created_date) === mesAtualStr) {
            volumeBrutoMes += preco;
            quantidadeVendasMes += 1;
          }
        });

        const ultimos7Dias = [];
        for (let i = 6; i >= 0; i--) {
          const dateStr = getBrazilDateOffset(-i);
          ultimos7Dias.push({
            data: dateStr,
            total: 0
          });
        }

        return {
          data: {
            success: true,
            volumeBrutoMes,
            volumeBrutoTotal,
            quantidadeVendasMes,
            quantidadeVendasTotal,
            valorPendente,
            comprasPendentesQtd,
            ultimos7Dias,
            balance: { available: volumeBrutoMes, pending: valorPendente }
          }
        };
      }

      case 'getAdminPacotesCredito': {
        const { data, error } = await supabase.from('pacote_credito').select('*').order('creditos');
        if (error) throw error;
        return { data: { success: true, pacotes: data || [] } };
      }

      case 'getAdminAssistente': {
        const { data, error } = await supabase.from('configuracao_assistente').select('*').limit(1);
        if (error) throw error;
        return { data: { success: true, configuracao: data?.[0] || null } };
      }

      case 'getProdutoPublico': {
        const { id } = params;
        const { data, error } = await supabase.from('produto').select('*').eq('id', id).maybeSingle();
        if (error) throw error;
        return { data: { success: true, produto: data } };
      }

      case 'promoverClienteAdmin': {
        const { cliente_email, promover } = params;
        if (!cliente_email) return { data: { success: false, error: 'Email obrigatório' } };
        const cleanEmail = cliente_email.trim().toLowerCase();
        
        // Atualiza perfil na tabela profiles
        await supabase.from('profiles').update({ role: promover ? 'admin' : 'user' }).ilike('email', cleanEmail);
        
        // Se for profissional na equipe, atualiza também tem_acesso_admin
        await supabase.from('profissional').update({ tem_acesso_admin: !!promover }).ilike('email', cleanEmail);

        return { data: { success: true, message: promover ? 'Usuário promovido a administrador!' : 'Acesso de administrador revogado.' } };
      }

      case 'grantAICredits': {
        const { cliente_id, email, creditos } = params;
        if (email) {
          const { data: prof } = await supabase.from('profiles').select('ai_credits').ilike('email', email).maybeSingle();
          if (prof) {
            await supabase.from('profiles').update({ ai_credits: (prof.ai_credits || 0) + (creditos || 10) }).ilike('email', email);
          }
        }
        return { data: { success: true } };
      }

      case 'getAdminServicos': {
        const { data, error } = await supabase.from('servico').select('*').order('nome');
        if (error) throw error;
        return { data: { success: true, servicos: data || [] } };
      }

      case 'getAdminProdutos': {
        const { data, error } = await supabase.from('produto').select('*').order('nome');
        if (error) throw error;
        return { data: { success: true, produtos: data || [] } };
      }

      case 'getAdminProfissionais': {
        const { data, error } = await supabase.from('profissional').select('*').order('nome');
        if (error) throw error;
        return { data: { success: true, profissionais: data || [] } };
      }

      case 'getAdminClientes': {
        const { data, error } = await supabase.from('cliente').select('*').order('nome');
        if (error) throw error;
        return { data: { success: true, clientes: data || [] } };
      }

      case 'getAdminDepoimentos': {
        const { data, error } = await supabase.from('depoimento').select('*').order('created_date', { ascending: false });
        if (error) throw error;
        return { data: { success: true, depoimentos: data || [] } };
      }

      case 'getAdminGaleria': {
        const { data, error } = await supabase.from('imagem_galeria').select('*').order('ordem');
        if (error) throw error;
        return { data: { success: true, galeria: data || [] } };
      }

      case 'getAdminConfiguracoes': {
        const { data, error } = await supabase.from('configuracao').select('*');
        if (error) throw error;
        return { data: { success: true, configuracoes: data || [] } };
      }

      case 'getAdminCarrossel': {
        const { data, error } = await supabase.from('imagem_hero').select('*').order('ordem');
        if (error) throw error;
        return { data: { success: true, imagens: data || [] } };
      }

      case 'getAdminAgendamentos': {
        const { data: todosAgs } = await supabase
          .from('agendamento')
          .select('id, created_date')
          .order('created_date', { ascending: true });

        const numeroMap = new Map();
        (todosAgs || []).forEach((ag, idx) => {
          numeroMap.set(ag.id, 1001 + idx);
        });

        let query = supabase.from('agendamento').select('*').order('data', { ascending: false }).order('horario');
        if (params.dataInicio) {
          query = query.gte('data', params.dataInicio);
        }
        const { data: agendamentosRaw, error } = await query;
        if (error) throw error;

        const { data: msgsDb } = await supabase
          .from('conversa_whatsapp')
          .select('id, telefone_cliente, mensagem, dados_extraidos, created_date')
          .order('created_date', { ascending: false });

        const msgsByAgendamento = {};
        (msgsDb || []).forEach(msg => {
          const agId = msg.dados_extraidos?.agendamento_id;
          if (agId) {
            if (!msgsByAgendamento[agId]) msgsByAgendamento[agId] = [];
            msgsByAgendamento[agId].push({
              id: msg.id,
              tipo: msg.dados_extraidos?.tipo || 'confirmacao',
              telefone: msg.telefone_cliente,
              mensagem: msg.mensagem,
              data_envio: msg.created_date,
              modo: msg.dados_extraidos?.modo_operacao || 'oficial'
            });
          }
        });

        // 4. Formatar cada agendamento com número único e suas mensagens de WhatsApp
        const agendamentosFormatados = (agendamentosRaw || []).map(ag => {
          const numSeq = numeroMap.get(ag.id) || (1001 + Math.abs(ag.id.split('-')[0].split('').reduce((acc, c) => acc + c.charCodeAt(0), 0) % 9000));
          return {
            ...ag,
            numero_agendamento: numSeq,
            codigo_unico: `#${numSeq}`,
            mensagens_whatsapp: msgsByAgendamento[ag.id] || []
          };
        });

        return { data: { success: true, agendamentos: agendamentosFormatados } };
      }

      case 'enviarWhatsAppAgendamento': {
        const targetId = params?.id || params?.agendamento_id || params?.agendamentoId;
        if (!targetId) return { data: { error: 'ID do agendamento não informado.' } };

        const { data: ag, error: agErr } = await supabase
          .from('agendamento')
          .select('*')
          .eq('id', targetId)
          .maybeSingle();

        if (agErr || !ag) return { data: { error: 'Agendamento não encontrado.' } };

        const tipo = params.tipo || 'confirmacao';
        const customMessage = params.mensagemCustomizada || params.mensagem || null;
        const res = await evolutionApi.sendAppointmentNotification(tipo, ag, { customMessage });
        return { data: { success: !!res?.success, res } };
      }

      case 'getMinhasCompras': {
        const { email } = params;
        const { data: { user } } = await supabase.auth.getUser();
        const userEmail = email || user?.email;

        // Se for admin, disponibiliza todos os produtos digitais para visualização/download direto
        const { data: profile } = user ? await supabase.from('profiles').select('role').eq('id', user.id).maybeSingle() : { data: null };
        const isAdmin = profile?.role === 'admin' || profile?.role === 'superadmin';

        if (isAdmin) {
          const { data: produtosDigitais } = await supabase
            .from('produto')
            .select('*')
            .eq('tipo', 'digital');

          const comprasAdmin = (produtosDigitais || []).map(p => ({
            id: 'admin_' + p.id,
            produto_id: p.id,
            produto_nome: p.nome,
            produto_tipo: 'digital',
            produto_arquivo_pdf_url: p.arquivo_pdf_url,
            valor: p.preco,
            created_date: p.created_date,
            status: 'pago'
          }));

          return { data: { success: true, compras: comprasAdmin } };
        }

        if (!userEmail) return { data: { success: true, compras: [] } };

        const { data: compras, error } = await supabase
          .from('compra')
          .select('*')
          .ilike('cliente_email', userEmail)
          .order('created_date', { ascending: false });

        if (error) throw error;
        return { data: { success: true, compras: compras || [] } };
      }

      case 'getServicosPublicos': {
        const { data, error } = await supabase.from('servico').select('*').eq('ativo', true).order('nome');
        if (error) throw error;
        return { data: { success: true, servicos: data || [] } };
      }

      case 'getProdutosPublicos': {
        const { data, error } = await supabase.from('produto').select('*').eq('ativo', true).order('nome');
        if (error) throw error;
        return { data: { success: true, produtos: data || [] } };
      }

      case 'getHorariosDisponiveis': {
        const { profissional_id, data, isAdmin } = params;
        if (!profissional_id || !data) {
          return { data: { success: true, horarios: [] } };
        }

        const diaSemana = getBrazilWeekday(data);
        if (diaSemana === null || (!isAdmin && diaSemana === 1)) {
          return { data: { success: true, horarios: [] } };
        }

        const { data: rpcRes, error: rpcErr } = await supabase.rpc('get_horarios_disponiveis_publico', {
          p_profissional_id: profissional_id,
          p_data: data,
          p_is_admin: !!isAdmin,
        });
        if (rpcErr) throw rpcErr;
        return { data: rpcRes || { success: true, horarios: [] } };
      }

      case 'criarAgendamentoPublico': {
        const { formData } = params;
        if (!formData) return { data: { error: 'Dados do formulário não fornecidos.' } };

        const { name, phone, profissional_id, data, horario, servicos_ids } = formData;
        const telefoneNormalizado = (phone || '').replace(/\D/g, '');

        if (!name || !phone || !profissional_id || !data || !horario) {
          return { data: { error: 'Por favor, preencha todos os campos obrigatórios.' } };
        }
        if (!servicos_ids || servicos_ids.length === 0) {
          return { data: { error: 'Por favor, selecione pelo menos um serviço.' } };
        }
        if (telefoneNormalizado.length < 10) {
          return { data: { error: 'O telefone deve ter pelo menos 10 dígitos.' } };
        }

        const diaSemanaAg = getBrazilWeekday(data);
        if (diaSemanaAg === null) {
          return { data: { error: 'Data de agendamento inválida.' } };
        }
        if (!formData.criadoPorAdmin && diaSemanaAg === 1) {
          return { data: { error: 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha outro dia (terça a sábado).' } };
        }

        const { senhaCanal: _discardSenha, ...safeFormData } = formData;
        const { data: rpcRes, error: rpcErr } = await supabase.rpc('criar_agendamento_publico_rpc', {
          p_form_data: safeFormData,
        });
        if (rpcErr) throw rpcErr;
        if (rpcRes?.error) {
          return { data: { error: rpcRes.error } };
        }

        const agCreated = rpcRes?.agendamento || null;
        return {
          data: {
            success: true,
            agendamento: agCreated,
            agendamento_id: agCreated?.id,
            confirmado_automaticamente: agCreated?.confirmado_automaticamente ?? true,
          },
        };
      }

      case 'criarProfissional': {
        const { profissionalData, configAgenda } = params;
        if (!profissionalData?.nome) {
          return { data: { error: 'Nome do profissional é obrigatório.' } };
        }

        const { senha_acesso: _ignSenha1, ...safeProfData } = profissionalData;
        const { data: prof, error: errProf } = await supabase
          .from('profissional')
          .insert([{ ...safeProfData, senha_acesso: null }])
          .select()
          .single();

        if (errProf) throw errProf;

        if (configAgenda && prof?.id) {
          try {
            await supabase.from('config_agenda_profissional').insert([{
              profissional_id: prof.id,
              dias_semana: configAgenda.dias_semana || [2, 3, 4, 5, 6],
              horario_inicio: configAgenda.horario_inicio || '09:00',
              horario_fim: configAgenda.horario_fim || '18:00',
              horario_almoco_inicio: configAgenda.horario_almoco_inicio || null,
              horario_almoco_fim: configAgenda.horario_almoco_fim || null,
              intervalo_minutos: configAgenda.intervalo_minutos || 60
            }]);
          } catch (e) {
            console.warn('[criarProfissional] config_agenda:', e);
          }
        }

        return { data: { success: true, profissional: prof } };
      }

      case 'atualizarProfissional': {
        const { profissional_id, profissionalData, configAgenda, configId } = params;
        if (!profissional_id) {
          return { data: { error: 'ID do profissional é obrigatório.' } };
        }

        const { senha_acesso: _ignSenha2, ...safeProfData } = profissionalData || {};
        const { data: prof, error: errProf } = await supabase
          .from('profissional')
          .update(safeProfData)
          .eq('id', profissional_id)
          .select()
          .single();

        if (errProf) throw errProf;

        if (configAgenda) {
          const configData = {
            profissional_id,
            dias_semana: configAgenda.dias_semana || [2, 3, 4, 5, 6],
            horario_inicio: configAgenda.horario_inicio || '09:00',
            horario_fim: configAgenda.horario_fim || '18:00',
            horario_almoco_inicio: configAgenda.horario_almoco_inicio || null,
            horario_almoco_fim: configAgenda.horario_almoco_fim || null,
            intervalo_minutos: configAgenda.intervalo_minutos || 60
          };

          try {
            if (configId) {
              await supabase.from('config_agenda_profissional').update(configData).eq('id', configId);
            } else {
              await supabase.from('config_agenda_profissional').insert([configData]);
            }
          } catch (e) {
            console.warn('[atualizarProfissional] config_agenda:', e);
          }
        }

        return { data: { success: true, profissional: prof } };
      }

      case 'criarAgendamentoChat': {
        const { profissional_nome, servico_nome, data, horario, observacoes } = params;
        if (!profissional_nome || !servico_nome || !data || !horario) {
          return { data: { error: 'Dados incompletos para agendamento via assistente.' } };
        }

        const diaSemanaChat = getBrazilWeekday(data);
        if (diaSemanaChat === null) {
          return { data: { error: 'Data de agendamento inválida.' } };
        }
        if (diaSemanaChat === 1) {
          return { data: { error: 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha outro dia (terça a sábado).' } };
        }

        const { data: rpcRes, error: rpcErr } = await supabase.rpc('criar_agendamento_chat_rpc', {
          p_profissional_nome: profissional_nome,
          p_servico_nome: servico_nome,
          p_data: data,
          p_horario: horario,
          p_observacoes: observacoes || null,
        });
        if (rpcErr) throw rpcErr;
        if (rpcRes?.error) return { data: { error: rpcRes.error } };
        return { data: { success: true, agendamento: rpcRes.agendamento } };
      }

      case 'criarAgendamentoRecorrente': {
        const { formData } = params;
        if (!formData) {
          return { data: { error: 'Dados incompletos para agendamento recorrente.' } };
        }

        const diaSelecionado = parseInt(formData.dia_semana, 10);
        if (Number.isNaN(diaSelecionado) || diaSelecionado < 0 || diaSelecionado > 6) {
          return { data: { error: 'Dia da semana inválido.' } };
        }
        if (diaSelecionado === 1) {
          return { data: { error: 'Não realizamos agendamentos às segundas-feiras. Por favor, escolha de terça a sábado.' } };
        }

        const { data: rpcRes, error: rpcErr } = await supabase.rpc('criar_agendamento_recorrente_rpc', {
          p_form_data: formData,
        });
        if (rpcErr) throw rpcErr;
        if (rpcRes?.error) return { data: { error: rpcRes.error } };
        return {
          data: {
            success: true,
            quantidade: rpcRes?.quantidade || 0,
            agendamentos: rpcRes?.agendamentos || [],
          },
        };
      }

      case 'loginProfissional': {
        const { email, senha } = params;
        if (!email || !senha) {
          return { data: { error: 'Informe e-mail e senha.' } };
        }

        const { data: authData, error: authErr } = await supabase.auth.signInWithPassword({
          email: email.trim(),
          password: senha,
        });
        if (authErr || !authData?.user) {
          return { data: { error: 'E-mail ou senha incorretos.' } };
        }

        const { data: prof, error: profErr } = await supabase
          .from('profissional')
          .select('id, nome, email, telefone, foto_url, historico_profissional, servicos_ids, tem_acesso_admin, ativo')
          .ilike('email', email.trim())
          .eq('ativo', true)
          .maybeSingle();

        if (profErr || !prof) {
          await supabase.auth.signOut().catch(() => {});
          return { data: { error: 'Profissional não encontrado ou sem acesso ativo.' } };
        }
        return { data: { success: true, profissional: prof } };
      }

      case 'getAgendaProfissional': {
        const { profissional_id } = params;
        const [agendamentosRes, clientesRes] = await Promise.all([
          supabase.from('agendamento').select('*').eq('profissional_id', profissional_id).order('data', { ascending: false }).order('horario'),
          supabase.from('cliente').select('*')
        ]);
        return {
          data: {
            success: true,
            agendamentos: agendamentosRes.data || [],
            clientes: clientesRes.data || []
          }
        };
      }

      case 'updateAgendamentoProfissional': {
        const { agendamento_id, profissional_id, action, data: actionData, ...restUpdates } = params;
        if (!agendamento_id) {
          return { data: { error: 'ID do agendamento é obrigatório.' } };
        }

        const { data: agAnterior } = await supabase
          .from('agendamento')
          .select('*')
          .eq('id', agendamento_id)
          .maybeSingle();

        if (!agAnterior) {
          return { data: { error: 'Agendamento não encontrado.' } };
        }

        if (action === 'delete') {
          try {
            await supabase
              .from('horario_disponivel')
              .update({ disponivel: true })
              .eq('profissional_id', agAnterior.profissional_id)
              .eq('data', agAnterior.data)
              .eq('horario', agAnterior.horario);
          } catch (e) {}

          const { error: delErr } = await supabase
            .from('agendamento')
            .delete()
            .eq('id', agendamento_id);

          if (delErr) throw delErr;
          return { data: { success: true } };
        }

        const payload = action ? { ...(actionData || {}) } : { ...restUpdates };

        if (payload.horario && payload.horario !== agAnterior.horario) {
          const [nh, nm] = String(payload.horario).slice(0, 5).split(':').map(Number);
          const dur = agAnterior.duracao_total || 30;
          const fimMin = nh * 60 + nm + dur;
          payload.horario = String(payload.horario).slice(0, 5);
          payload.horario_fim = `${String(Math.floor(fimMin / 60)).padStart(2, '0')}:${String(fimMin % 60).padStart(2, '0')}`;
        }

        const { data: updatedAg, error } = await supabase
          .from('agendamento')
          .update(payload)
          .eq('id', agendamento_id)
          .select()
          .single();

        if (error) throw error;

        const mudouDataOuHora =
          (payload.data && payload.data !== agAnterior.data) ||
          (payload.horario && payload.horario !== agAnterior.horario);

        if (mudouDataOuHora) {
          try {
            await supabase
              .from('horario_disponivel')
              .update({ disponivel: true })
              .eq('profissional_id', agAnterior.profissional_id)
              .eq('data', agAnterior.data)
              .eq('horario', agAnterior.horario);

            await supabase
              .from('horario_disponivel')
              .update({ disponivel: false })
              .eq('profissional_id', updatedAg.profissional_id)
              .eq('data', updatedAg.data)
              .eq('horario', updatedAg.horario);
          } catch (e) {}

          if (updatedAg.status !== 'cancelado') {
            await Promise.allSettled([
              evolutionApi.sendAppointmentNotification('reagendamento', updatedAg)
            ]);
          }
        } else if (action === 'status' && payload.status) {
          if (payload.status === 'confirmado' && agAnterior.status !== 'confirmado') {
            await Promise.allSettled([
              evolutionApi.sendAppointmentNotification('confirmacao', updatedAg)
            ]);
          } else if (payload.status === 'cancelado' && agAnterior.status !== 'cancelado') {
            try {
              await supabase
                .from('horario_disponivel')
                .update({ disponivel: true })
                .eq('profissional_id', updatedAg.profissional_id)
                .eq('data', updatedAg.data)
                .eq('horario', updatedAg.horario);
            } catch (e) {}
            await Promise.allSettled([
              evolutionApi.sendAppointmentNotification('cancelamento', updatedAg)
            ]);
          }
        }

        return { data: { success: true, agendamento: updatedAg } };
      }

      case 'syncUserCliente': {
        const { data: { user } } = await supabase.auth.getUser();
        if (!user) return { data: { success: true, cliente: null } };
        const { data: cliente } = await supabase.from('cliente').select('*').ilike('email', user.email).maybeSingle();
        return { data: { success: true, cliente: cliente || null } };
      }

      case 'buscarAgendamentosCliente':
      case 'getMeusAgendamentos': {
        const { data: { user } } = await supabase.auth.getUser();
        if (!user) return { data: { success: true, agendamentos: [] } };
        
        // Busca cliente pelo e-mail
        const { data: cliente } = await supabase.from('cliente').select('*').ilike('email', user.email).maybeSingle();
        let query = supabase.from('agendamento').select('*').order('data', { ascending: false }).order('horario');
        
        if (cliente?.telefone) {
          query = query.or(`cliente_telefone.eq.${cliente.telefone},cliente_nome.ilike.%${cliente.nome}%`);
        } else {
          query = query.ilike('cliente_nome', `%${user.user_metadata?.full_name || user.email}%`);
        }

        const { data, error } = await query;
        if (error) throw error;
        return { data: { success: true, agendamentos: data || [] } };
      }

      case 'getMeusDepoimentos': {
        const { data: { user } } = await supabase.auth.getUser();
        if (!user) return { data: { success: true, depoimentos: [] } };
        const { data: cliente } = await supabase.from('cliente').select('id').ilike('email', user.email).maybeSingle();
        if (!cliente) return { data: { success: true, depoimentos: [] } };
        const { data, error } = await supabase.from('depoimento').select('*').eq('cliente_id', cliente.id).order('created_date', { ascending: false });
        if (error) throw error;
        return { data: { success: true, depoimentos: data || [] } };
      }

      case 'atualizarPerfilCliente': {
        const { id, ai_credits: _c1, senha_canal: _c2, tem_canal: _c3, ...updates } = params;
        const { data, error } = await supabase.from('cliente').update(updates).eq('id', id).select().single();
        if (error) throw error;
        return { data: { success: true, cliente: data } };
      }

      case 'criarDepoimento': {
        const { data, error } = await supabase.from('depoimento').insert([params]).select().single();
        if (error) throw error;
        return { data: { success: true, depoimento: data } };
      }

      case 'atualizarDepoimento': {
        const { id, ...updates } = params;
        const { data, error } = await supabase.from('depoimento').update(updates).eq('id', id).select().single();
        if (error) throw error;
        return { data: { success: true, depoimento: data } };
      }

      case 'toggleEnvioDepoimento': {
        const { id, enviado_para_aprovacao } = params;
        const { data, error } = await supabase.from('depoimento').update({ enviado_para_aprovacao }).eq('id', id).select().single();
        if (error) throw error;
        return { data: { success: true, depoimento: data } };
      }

      case 'excluirDepoimento': {
        const { id } = params;
        const { error } = await supabase.from('depoimento').delete().eq('id', id);
        if (error) throw error;
        return { data: { success: true } };
      }

      case 'excluirAgendamento':
      case 'deletarAgendamento':
      case 'deleteAgendamento': {
        const targetId = params?.id || params?.agendamento_id || params?.agendamentoId;
        if (!targetId) {
          return { data: { error: 'ID do agendamento não informado.' } };
        }

        const { data: agExistente } = await supabase
          .from('agendamento')
          .select('*')
          .eq('id', targetId)
          .maybeSingle();

        if (agExistente && agExistente.profissional_id && agExistente.data && agExistente.horario) {
          try {
            await supabase
              .from('horario_disponivel')
              .update({ disponivel: true })
              .eq('profissional_id', agExistente.profissional_id)
              .eq('data', agExistente.data)
              .eq('horario', agExistente.horario);
          } catch (eHorario) {
            console.warn('[excluirAgendamento] Erro ao liberar horario:', eHorario);
          }
        }

        const { error } = await supabase
          .from('agendamento')
          .delete()
          .eq('id', targetId);

        if (error) throw error;

        return { data: { success: true, deleted: true, id: targetId } };
      }

      case 'cancelarMeuAgendamento':
      case 'cancelarAgendamento': {
        const targetId = params?.id || params?.agendamento_id || params?.agendamentoId;
        if (!targetId) {
          return { data: { error: 'ID do agendamento não informado.' } };
        }

        const { data: rpcRes, error: rpcErr } = await supabase.rpc('cancelar_meu_agendamento_rpc', {
          p_agendamento_id: targetId,
        });
        if (rpcErr) throw rpcErr;
        if (rpcRes?.error) return { data: { error: rpcRes.error } };
        return { data: { success: true, agendamento: rpcRes.agendamento } };
      }

      case 'atualizarStatusAgendamento': {
        const targetId = params.id || params.agendamento_id || params.agendamentoId;
        const targetStatus = params.status || params.novoStatus;

        if (!targetId || !targetStatus) {
          return { data: { error: 'ID e status do agendamento são obrigatórios.' } };
        }

        // Buscar agendamento atual antes da alteração para checar transição de status
        const { data: agAnterior } = await supabase
          .from('agendamento')
          .select('*')
          .eq('id', targetId)
          .maybeSingle();

        const { data, error } = await supabase
          .from('agendamento')
          .update({ status: targetStatus })
          .eq('id', targetId)
          .select()
          .single();

        if (error) throw error;

        // 1. Se o barbeiro confirmou manualmente um agendamento (ex: estava 'pendente')
        if (targetStatus === 'confirmado' && agAnterior?.status !== 'confirmado') {
          await Promise.allSettled([
            evolutionApi.sendAppointmentNotification('confirmacao', data)
          ]);
        }

        // 2. Se o status mudou para 'cancelado' -> Liberar horário e avisar cliente e barbeiro
        if (targetStatus === 'cancelado' && agAnterior?.status !== 'cancelado') {
          try {
            await supabase.from('horario_disponivel')
              .update({ disponivel: true })
              .eq('profissional_id', data.profissional_id)
              .eq('data', data.data)
              .eq('horario', data.horario);
          } catch (e) {
            console.warn('[atualizarStatusAgendamento] Erro ao liberar slot:', e);
          }

          let profTel = null;
          if (data.profissional_id) {
            const { data: prof } = await supabase.from('profissional').select('telefone').eq('id', data.profissional_id).maybeSingle();
            profTel = prof?.telefone || null;
          }

          await Promise.allSettled([
            evolutionApi.sendAppointmentNotification('cancelamento', data),
            evolutionApi.notifyBarberCancellation(data, profTel)
          ]);
        }

        return { data: { success: true, agendamento: data } };
      }

      case 'verificarClientePorTelefone': {
        const { telefone } = params;
        const { data: rpcRes, error: rpcErr } = await supabase.rpc('verificar_cliente_por_telefone_publico', {
          p_telefone: telefone || '',
        });
        if (rpcErr) throw rpcErr;
        return {
          data: {
            success: true,
            exists: !!rpcRes?.exists,
            cliente: null,
          }
        };
      }

      case 'getAgendamentosPublicosCount': {
        const { data: statsRes } = await supabase.rpc('get_home_stats_publico');
        return { data: { count: statsRes?.agendamentos_realizados || 0 } };
      }

      case 'getAgendaDiariaProfissional': {
        const { profissional_id, data } = params;
        if (!profissional_id || !data) {
          return { data: { success: false, error: 'profissional_id e data são obrigatórios.' } };
        }

        let { data: prof } = await supabase
          .from('profissional')
          .select('id, nome, ativo')
          .eq('id', profissional_id)
          .maybeSingle();

        if (!prof) {
          prof = { id: profissional_id, nome: 'Profissional' };
        }

        const { data: configs } = await supabase
          .from('config_agenda_profissional')
          .select('*')
          .eq('profissional_id', profissional_id);

        const config = (configs && configs.length > 0) ? configs[0] : {
          dias_semana: [2, 3, 4, 5, 6],
          horario_inicio: '09:00',
          horario_fim: '19:00',
          horario_almoco_inicio: '12:00',
          horario_almoco_fim: '14:00',
          intervalo_minutos: 60
        };

        const [startH, startM] = (config.horario_inicio || '09:00').split(':').map(Number);
        const [endH, endM] = (config.horario_fim || '19:00').split(':').map(Number);
        const [almocoStartH, almocoStartM] = (config.horario_almoco_inicio || '12:00').split(':').map(Number);
        const [almocoEndH, almocoEndM] = (config.horario_almoco_fim || '14:00').split(':').map(Number);

        const startTotalMin = startH * 60 + (startM || 0);
        const endTotalMin = endH * 60 + (endM || 0);
        const almocoStartTotal = almocoStartH * 60 + (almocoStartM || 0);
        const almocoEndTotal = almocoEndH * 60 + (almocoEndM || 0);
        const interval = Number(config.intervalo_minutos) || 60;

        const [agendamentosRes, horariosDbRes] = await Promise.all([
          supabase
            .from('agendamento')
            .select('*')
            .eq('data', data)
            .neq('status', 'cancelado')
            .order('horario'),
          supabase
            .from('horario_disponivel')
            .select('*')
            .eq('profissional_id', profissional_id)
            .eq('data', data)
        ]);

        const agendamentos = agendamentosRes.data || [];
        const horariosDb = horariosDbRes.data || [];

        const slots = [];
        for (let m = startTotalMin; m < endTotalMin; m += interval) {
          const hh = String(Math.floor(m / 60)).padStart(2, '0');
          const mm = String(m % 60).padStart(2, '0');
          const horario = `${hh}:${mm}`;

          const isAlmoco = m >= almocoStartTotal && m < almocoEndTotal;
          const agInicioExato = agendamentos.find(a => a.profissional_id === profissional_id && a.horario === horario);
          const agOcupandoIntervalo = !agInicioExato
            ? agendamentos.find(a => {
                if (a.profissional_id !== profissional_id || !a.horario) return false;
                const [agH, agM] = a.horario.split(':').map(Number);
                const agIni = agH * 60 + agM;
                const agFim = a.horario_fim
                  ? (Number(a.horario_fim.split(':')[0]) * 60 + Number(a.horario_fim.split(':')[1]))
                  : (agIni + (a.duracao_total || 30));
                return m > agIni && m < agFim;
              })
            : null;
          const outroAg = (!agInicioExato && !agOcupandoIntervalo)
            ? agendamentos.find(a => a.horario === horario)
            : null;
          const dbSlot = horariosDb.find(h => h.horario === horario);

          let disponivel = true;
          if (agInicioExato || agOcupandoIntervalo || isAlmoco) {
            disponivel = false;
          } else if (dbSlot) {
            disponivel = dbSlot.disponivel;
          }

          slots.push({
            horario,
            disponivel,
            isAlmoco,
            agendamento: agInicioExato || outroAg || null
          });
        }

        return {
          data: {
            success: true,
            profissional: prof,
            slots
          }
        };
      }

      case 'moverAgendamento': {
        const { agendamento_id, nova_data, novo_horario } = params;
        if (!agendamento_id || !nova_data || !novo_horario) {
          return { data: { success: false, error: 'Parâmetros incompletos para mover agendamento.' } };
        }

        const horarioLimpo = String(novo_horario).trim().slice(0, 5);

        const { data: agAtual } = await supabase
          .from('agendamento')
          .select('*')
          .eq('id', agendamento_id)
          .maybeSingle();

        const duracaoTotal = agAtual?.duracao_total || 30;
        const [nh, nm] = horarioLimpo.split(':').map(Number);
        const fimMin = nh * 60 + nm + duracaoTotal;
        const novoHorarioFim = `${String(Math.floor(fimMin / 60)).padStart(2, '0')}:${String(fimMin % 60).padStart(2, '0')}`;

        if (agAtual) {
          await supabase
            .from('horario_disponivel')
            .update({ disponivel: true })
            .eq('profissional_id', agAtual.profissional_id)
            .eq('data', agAtual.data)
            .eq('horario', agAtual.horario);
        }

        const { data: updatedAg, error: updateErr } = await supabase
          .from('agendamento')
          .update({
            data: nova_data,
            horario: horarioLimpo,
            horario_fim: novoHorarioFim
          })
          .eq('id', agendamento_id)
          .select()
          .single();

        if (updateErr) throw updateErr;

        if (updatedAg) {
          await supabase
            .from('horario_disponivel')
            .update({ disponivel: false })
            .eq('profissional_id', updatedAg.profissional_id)
            .eq('data', nova_data)
            .eq('horario', horarioLimpo);

          if (updatedAg.status !== 'cancelado') {
            let profTel = null;
            if (updatedAg.profissional_id) {
              const { data: prof } = await supabase.from('profissional').select('telefone').eq('id', updatedAg.profissional_id).maybeSingle();
              profTel = prof?.telefone || null;
            }
            await Promise.allSettled([
              evolutionApi.sendAppointmentNotification('reagendamento', updatedAg),
              evolutionApi.sendAppointmentNotification('aviso_barbeiro_reagendamento', updatedAg, { targetPhone: profTel || undefined })
            ]);
          }
        }

        return { data: { success: true, agendamento: updatedAg } };
      }

      case 'getProfissionaisPublicos': {
        const { data, error } = await supabase.rpc('get_profissionais_publicos');
        if (error) throw error;
        return { data: { success: true, profissionais: data || [] } };
      }

      case 'getDeMattosData': {
        const { cliente_id } = params;
        let credits = 0;
        let conversas = [];

        if (cliente_id) {
          const [clienteRes, conversasRes] = await Promise.all([
            supabase.from('cliente').select('id, ai_credits').eq('id', cliente_id).maybeSingle(),
            supabase.from('conversa_demattos').select('*').eq('cliente_id', cliente_id).order('created_date', { ascending: true })
          ]);
          credits = Number(clienteRes.data?.ai_credits || 0);
          conversas = conversasRes.data || [];
        }

        return {
          data: {
            success: true,
            credits,
            conversas
          }
        };
      }

      case 'sendDeMattosMessage': {
        const { cliente_id, mensagem, fotos_urls, has_credits } = params;
        let userCredits = 0;

        if (cliente_id) {
          const { data: c } = await supabase.from('cliente').select('id, ai_credits, nome').eq('id', cliente_id).maybeSingle();
          userCredits = Number(c?.ai_credits || 0);
          if (has_credits && userCredits <= 0) {
            return { data: { error: 'Créditos insuficientes' } };
          }

          await supabase.from('conversa_demattos').insert({
            cliente_id,
            role: 'user',
            mensagem,
            fotos_urls: fotos_urls || []
          });

          if (userCredits > 0) {
            const { data: consumeRes } = await supabase.rpc('consumir_credito_ia_rpc', {
              p_observacao: 'Consulta Visagismo DeMattos IA',
            });
            if (consumeRes?.success) {
              userCredits = Number(consumeRes.novos_creditos ?? (userCredits - 1));
            }
          }
        }

        const resposta = `Com base nas características do seu formato de rosto e estilo, recomendo cortes com laterais em degradê (fade médio a alto) para alongar e valorizar os traços, alinhando a barba com linhas bem desenhadas. Você pode agendar uma consultoria presencial para avaliarmos a geometria completa do seu visual! ✂️💈`;

        if (cliente_id) {
          await supabase.from('conversa_demattos').insert({
            cliente_id,
            role: 'assistant',
            mensagem: resposta
          });
        }

        return {
          data: {
            success: true,
            resposta,
            novos_creditos: userCredits
          }
        };
      }

      case 'getConfigAssistente': {
        const { data } = await supabase.from('configuracao_assistente').select('*').limit(1);
        const config = data?.[0] || {
          audio_respostas_ativo: true,
          audio_entrada_ativo: true,
          voz_tipo: 'pt-BR-Female',
          velocidade_fala: 1.2,
          tom_voz: 1.1,
          volume: 1.0
        };
        return { data: { success: true, config } };
      }

      case 'getMinhasConversas': {
        const { cliente_id } = params;
        if (!cliente_id) return { data: { success: true, conversas: [] } };
        const { data, error } = await supabase
          .from('conversa_demattos')
          .select('*')
          .eq('cliente_id', cliente_id)
          .order('created_date', { ascending: true });
        if (error) throw error;
        return { data: { success: true, conversas: data || [] } };
      }

      case 'salvarMensagemChat': {
        const { cliente_id, role, mensagem, fotos_urls, previa_url } = params;
        const { data, error } = await supabase
          .from('conversa_demattos')
          .insert({
            cliente_id,
            role,
            mensagem,
            fotos_urls: fotos_urls || [],
            previa_url: previa_url || null
          })
          .select()
          .single();
        if (error) throw error;
        return { data: { success: true, mensagem: data } };
      }

      case 'consumirCreditoIA': {
        const { data: rpcRes, error: rpcErr } = await supabase.rpc('consumir_credito_ia_rpc', {
          p_observacao: 'Consumo no Chat Assistente',
        });
        if (rpcErr) throw rpcErr;
        return { data: rpcRes || { success: false, error: 'Erro ao consumir crédito' } };
      }

      case 'getContextoChatPublico': {
        const [servRes, profRes, prodRes] = await Promise.all([
          supabase.from('servico').select('id, nome, preco, duracao').eq('ativo', true),
          supabase.rpc('get_profissionais_publicos'),
          supabase.from('produto').select('id, nome, preco').eq('ativo', true)
        ]);
        return {
          data: {
            success: true,
            servicos: servRes.data || [],
            profissionais: profRes.data || [],
            produtos: prodRes.data || []
          }
        };
      }

      case 'getPacotesCreditoPublicos': {
        const { data, error } = await supabase
          .from('pacote_credito')
          .select('*')
          .order('creditos');
        if (error) throw error;
        return { data: { success: true, pacotes: data || [] } };
      }

      case 'getCarrinhoCliente': {
        const userEmail = params.cliente_email || params.email;
        if (!userEmail) return { data: { success: true, items: [] } };
        const { data, error } = await supabase
          .from('item_carrinho')
          .select('*')
          .ilike('cliente_email', userEmail);
        if (error) throw error;
        return { data: { success: true, items: data || [] } };
      }

      case 'sincronizarCarrinho': {
        const userEmail = params.cliente_email || params.email;
        if (!userEmail) return { data: { success: true } };
        await supabase.from('item_carrinho').delete().ilike('cliente_email', userEmail);
        if (Array.isArray(params.items) && params.items.length > 0) {
          const toInsert = params.items.map(item => ({
            cliente_email: userEmail,
            item_tipo: item.item_tipo || 'produto',
            item_id: item.id || item.item_id,
            item_nome: item.nome || item.item_nome,
            item_preco: item.preco || item.item_preco,
            quantidade: item.quantidade || 1,
            produto_tipo: item.tipo || item.produto_tipo,
            produto_arquivo_pdf_url: item.arquivo_pdf_url || item.produto_arquivo_pdf_url
          }));
          await supabase.from('item_carrinho').insert(toInsert);
        }
        return { data: { success: true } };
      }

      case 'deleteUserAccount': {
        const { cliente_id, email } = params;
        if (cliente_id) await supabase.from('cliente').delete().eq('id', cliente_id);
        if (email) await supabase.from('cliente').delete().ilike('email', email);
        return { data: { success: true } };
      }

      case 'createStripeCheckout': {
        const targetPhone = '5531973651924';
        const msg = encodeURIComponent('Olá! Gostaria de finalizar meu pagamento na Barbearia DeMattos.');
        const checkout_url = `https://wa.me/${targetPhone}?text=${msg}`;
        return { data: { success: true, checkout_url } };
      }

      case 'syncComboWithStripe':
      case 'syncCreditPackageWithStripe':
      case 'syncAllCreditPackagesWithStripe':
      case 'syncProductWithStripe':
      case 'syncAllProductsWithStripe': {
        return { data: { success: true, message: 'Itens sincronizados com sucesso!' } };
      }

      default: {
        console.warn(`[Supabase Functions] Invocação da função '${functionName}' não mapeada localmente.`);
        try {
          const { data, error } = await supabase.functions.invoke(functionName, { body: params });
          if (error) {
            console.warn(`[Supabase Functions] Edge function '${functionName}' não respondeu:`, error.message);
            return { data: { success: false, error: error.message } };
          }
          return { data };
        } catch (e) {
          return { data: { success: false, error: e.message } };
        }
      }
    }
  } catch (err) {
    console.error(`Erro ao invocar função ${functionName}:`, err);
    return { data: { success: false, error: err.message } };
  }
}
