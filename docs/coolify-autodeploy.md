# Auto-deploy seguro no Coolify por digest (`@sha256:...`)

## Fluxo
1. Push/merge na `main` dispara o `CRM CI` (RuboCop, Brakeman, RSpec, Docker build).
2. Quando o `CRM CI` conclui com sucesso, o workflow `.github/workflows/docker-publish-ghcr.yml` constrói e publica a imagem em `ghcr.io/murilloimparavel/evo-ai-crm-community` e captura o **digest imutável** (`steps.build_push.outputs.digest`).
3. O passo `Promote digest to Coolify` executa `scripts/deploy/coolify_promote.py`:
   - Rejeita qualquer tag mutável (exige `@sha256:<64 hex>`).
   - Lê o `docker_compose_raw` atual do serviço Coolify (`COOLIFY_SERVICE_UUID`) e guarda em memória para rollback.
   - Atualiza **somente** a linha `image:` de `evocrm_crm` e `evocrm_crm_sidekiq`, preservando frontend, processor, bot_runtime, auth, bancos e env vars intactos.
   - Aplica via `PATCH /api/v1/services/{uuid}` e dispara `POST /api/v1/services/{uuid}/restart`.
   - Valida 3 respostas consecutivas `HTTP 200` em `COOLIFY_CRM_HEALTH_URL` (`/health/ready`).
   - Se o healthcheck falhar, restaura automaticamente o `docker_compose_raw` anterior e reinicia o serviço (**rollback automático**).

## Secrets e variáveis no GitHub (`murilloimparavel/evo-ai-crm-community`)
- Secret: `COOLIFY_API_TOKEN`
- Vars: `COOLIFY_BASE_URL`, `COOLIFY_SERVICE_UUID`, `COOLIFY_CRM_HEALTH_URL`
