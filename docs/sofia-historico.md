# Histórico da Sofia em conversas bloqueadas

Correção local para mensagens recebidas e públicas que passam pelo registro persistente do Bot Runtime. Não exige migração. A geração de respostas segue as regras de status, etiqueta e atribuição.

## Fluxo

O registro da mensagem na fila do CRM passa a escolher uma única rota. Se o status ou a etiqueta impedir o atendimento durante a avaliação ou antes do envio, o CRM registra a decisão em bot_runtime_deliveries e envia apenas um evento de sessão. As novas tentativas mantêm essa decisão, inclusive após a retirada da etiqueta. A entrega para o runtime continua separada da confirmação de histórico.

O identificador de evento é crm-message-<UUID da mensagem>. Duas mensagens com texto igual têm identificadores diferentes. O Processor precisa verificar esse identificador sob exclusão mútua por sessão antes de gravar. Uma resposta perdida pode gerar várias requisições para um único evento. O job periódico recupera entregas vencidas. Uma nota privada não deve entrar no histórico.

## Como interpretar as entregas

| Estado observado | Significado |
|---|---|
| skipped_reason começa com conversation_gate e skipped_at está vazio | Histórico pendente, sem autorização para responder |
| skipped_reason começa com history_synced e skipped_at está preenchido | O Processor confirmou o evento ou reconheceu uma repetição |
| skipped_reason começa com conversation_gate e skipped_at está preenchido | Descarte antigo, sem prova de sincronização |
| runtime_in_flight | Tentativa de envio ao runtime iniciada, sem confirmação persistida |
| runtime_outcome_unknown | A conversa foi bloqueada após tentativa de resultado incerto. Conferir o turno e os eventos antes de compensar |
| history_target_mismatch, bot_assignment_changed ou bot_inactive | Não copiar conteúdo para outro bot. Conferir o destino original |
| delivered_at preenchido | O caminho normal foi concluído. Isso por si só não comprova cada evento individual de um lote |

Tratar separadamente as entregas antigas. Comparar a identidade da mensagem e a sessão original com os eventos e os identificadores dos lotes. Não deduplicar por texto. Não executar novamente a resposta da IA. Antes de eventual reversão, drenar ou isolar as entregas pendentes, pois a versão antiga ignora a rota de histórico persistida.

## Reconciliação automática de descartes antigos

A tarefa ReconcileHistoryJob está agendada a cada minuto. A recuperação fica inativa por padrão. Exige Bot Runtime habilitado e dois UUIDs definidos em BOT_RUNTIME_HISTORY_BOT_ID (bot do CRM) e BOT_RUNTIME_HISTORY_AGENT_ID (agente do Processor). Nenhum ambiente compartilhado foi configurado.

A janela adotada é de sete dias de descartes, até 20 candidatos por execução. São elegíveis descartes por status ou etiqueta na primeira tentativa, sem erro, envio confirmado ou outra entrega da mesma mensagem. O job verifica o remetente, o contato, a caixa, a atribuição ativa, o bot, o agente de destino e o texto original. Mensagens privadas, importadas, revogadas, apagadas ou alteradas ficam fora da recuperação automática.

A tarefa mantém skipped_at preenchido. Assim o worker de atendimento não volta a responder a conversas antigas. A reserva dura cinco minutos. O prefixo repair indica uma tentativa em curso ou que aguarda retomada. Uma resposta bem-sucedida registra history_synced. Falta de confirmação permite até cinco tentativas de reparo dentro da janela, com espera progressiva. O limite compartilhado de sincronização adia o envio sem consumir tentativa. Incompatibilidade de destino, conteúdo ou falhas persistentes levam a history_review. Registros vencidos, lotes já entregues e resultados incertos exigem conferência separada.

O Processor precisa da verificação de invocation_id sob bloqueio de sessão. A recuperação usa o POST idempotente de evento. A chave de um lote do Runtime difere das chaves de cada mensagem. Um lote confirmado pode representar várias mensagens em um único turno, e ausência de evento individual não prova perda. O job não reabre esses lotes.

## Mídias e validação local

O histórico inclui texto, resumo de tipos e quantidades e, se já disponível, a transcrição armazenada do áudio. Não busca arquivos externos nem solicita transcrição. O resumo não transmite binários, nomes de arquivos ou URLs dos anexos. Transcrições que chegam após a confirmação não atualizam retroativamente o evento. O cliente de sincronização deixa de registrar os corpos HTTP.

Passaram 195 exemplos do CRM, 48 testes do pacote de processamento em lote do Runtime e quatro testes do Processor. O lote sintético com quatro entregas preservou três IDs únicos, dois textos iguais distintos, áudio e imagem. As chamadas de IA e de resposta foram simuladas.

O ensaio de mídia usou OGG de silêncio, PNG, MP4 e TXT locais, com uma transcrição fictícia previamente cadastrada. O armazenamento de teste devolveu os mesmos bytes. Cinco eventos gerados pelo CRM foram submetidos ao manipulador do Processor e repetidos na ordem inversa. A sessão ADK no PostgreSQL manteve cinco IDs, textos, autores e horários. Sessão pré-criada, autenticação, consulta ao agente e transporte simulados. Os testes não comprovam transcrição de fala real, processamento por canais externos ou a recuperação de dados de produção.
