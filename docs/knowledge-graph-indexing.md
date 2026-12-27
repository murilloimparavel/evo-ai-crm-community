# Reindexação do grafo de conhecimento

O retrieval usa apenas fatos já persistidos e não chama o extrator nem o provider. O digest `knowledge-graph-v2` inclui o conteúdo da entrada e a identidade efetiva do perfil (provider, modelo e revisão), sem credenciais. Se conteúdo ou perfil diferirem do digest dos fatos, o retrieval ignora esses fatos até a reindexação.

## Alterações de perfil

- Alterar `knowledge_graph_provider` ou `knowledge_graph_model` de uma base ativa inicia a reindexação dos artigos publicados daquela base em páginas de até 100 entradas. Cada artigo elegível pode gerar uma chamada de extração. A fila confirma o perfil antes de cada página e o worker rejeita a gravação se conteúdo ou perfil mudarem durante a chamada.
- A identidade do perfil herdado não consulta `GlobalConfig`, Redis, credenciais ou rede durante retrieval. Sempre incremente `KNOWLEDGE_GRAPH_PROFILE_REVISION` ao alterar modelo/provider herdado, credencial, endpoint ou política de seleção. Essa revisão é uma versão operacional, nunca uma chave ou segredo.
- O ETL automático respeita `KNOWLEDGE_GRAPH_ETL_ENABLED=true`. Com o ETL desligado, a alteração invalida os fatos para retrieval, mas não os reprocessa.

## Backfill e custo

`KNOWLEDGE_GRAPH_ETL_ENABLED=true bundle exec rake knowledge_graph:backfill` enfileira até 1.000 artigos ativos publicados por execução. Para reindexar somente uma base, informe `KNOWLEDGE_GRAPH_BASE_ID=<id>`. Use `KNOWLEDGE_GRAPH_AFTER_ID` com o cursor impresso pela tarefa para continuar; `KNOWLEDGE_GRAPH_MAX_JOBS` limita a quantidade e `KNOWLEDGE_GRAPH_BATCH_SIZE` controla os grupos de enfileiramento (padrão 100). A execução evita inferência quando o digest do artigo e do perfil já está indexado.

`KNOWLEDGE_GRAPH_ETL_ENABLED=true bundle exec rake knowledge_graph:retry_failed` reprocessa artigos que terminaram em estado `failed`, também dentro do limite por execução. Workers repetem somente erros transitórios, até três tentativas adicionais. Falhas de configuração, schema ou conteúdo permanecem disponíveis para revisão e reprocessamento manual após corrigir a causa.

O custo de reindexar um artigo é uma chamada ao provider, limitada pelo extrator a 12.000 caracteres de entrada e 20 fatos. Uma troca explícita de perfil de base agenda todos os artigos publicados dessa base; uma mudança de revisão herdada invalida o conjunto de artigos e requer backfill paginado.
