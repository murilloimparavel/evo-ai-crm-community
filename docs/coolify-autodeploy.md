# Publicação da imagem CRM e verificação no Coolify

## Fluxo de publicação

1. Push/merge na `main` dispara o `CRM CI` (RuboCop, Brakeman, RSpec e build Docker).
2. Após sucesso do `CRM CI`, `.github/workflows/docker-publish-ghcr.yml` constrói e publica a imagem em `ghcr.io/murilloimparavel/evo-ai-crm-community`, com tags `latest` e `sha-<commit>`.
3. O workflow termina após publicar no GHCR. Ele não altera nem reinicia serviços no Coolify.

## Promoção coordenada

O agregador crcn-evocrm-community fixa a revisão do CRM, verifica a homologação e promove CRM e Sidekiq pelo mesmo digest. Consulte docs/ENTREGA-1.md no agregador para ativação, monitoramento e recuperação.

O utilitário scripts/deploy/coolify_promote.py mantém o planejamento em memória e a leitura de saúde. A execução direta encerra com erro antes de acessar a rede. Remova o acesso do workflow às credenciais de produção na transição autorizada e verifique se não há webhooks de publicação independentes no Coolify.
